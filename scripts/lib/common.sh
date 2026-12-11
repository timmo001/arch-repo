#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC2034
REPOSITORY_CONFIG="$ROOT_DIR/config/repository.json"
export PACKAGE_CONFIG="$ROOT_DIR/config/packages.json"

require_command() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'Required command missing: %s\n' "$1" >&2
    exit 1
  }
}

config_value() {
  jq -er "$1" "$REPOSITORY_CONFIG"
}

fingerprint_file() {
  printf '%s/keys/FINGERPRINT\n' "$ROOT_DIR"
}

public_key_file() {
  printf '%s/keys/timmo-arch-repo.asc\n' "$ROOT_DIR"
}

require_key_material() {
  local key fingerprint
  key="$(public_key_file)"
  fingerprint="$(fingerprint_file)"
  [[ -s "$key" ]] || { printf 'Missing public key: %s\n' "$key" >&2; exit 1; }
  [[ -s "$fingerprint" ]] || { printf 'Missing fingerprint: %s\n' "$fingerprint" >&2; exit 1; }
}

normalised_fingerprint() {
  tr -d '[:space:]' < "$(fingerprint_file)" | tr '[:lower:]' '[:upper:]'
}

verify_public_key() {
  require_command gpg
  require_key_material
  local actual expected
  expected="$(normalised_fingerprint)"
  [[ "$expected" =~ ^[A-F0-9]{40}$ ]] || { printf 'Invalid configured fingerprint\n' >&2; exit 1; }
  actual="$(gpg --batch --with-colons --import-options show-only --import "$(public_key_file)" 2>/dev/null | awk -F: '$1 == "fpr" { print toupper($10); exit }')"
  [[ "$actual" == "$expected" ]] || { printf 'Public key fingerprint mismatch\n' >&2; exit 1; }
}

import_signing_key() {
  local signing_key="$1" expected secret_fingerprints
  expected="$(normalised_fingerprint)"
  gpg --batch --import "$signing_key" >/dev/null
  secret_fingerprints="$(gpg --batch --with-colons --list-secret-keys | awk -F: '$1 == "fpr" { print toupper($10) }')"
  grep -qx "$expected" <<< "$secret_fingerprints" || {
    printf 'Signing key does not contain the published primary fingerprint\n' >&2
    exit 1
  }
}

gpg_sign() {
  local args=(--batch --yes --local-user "$(normalised_fingerprint)")
  if [[ -n "${ARCH_REPO_SIGNING_PASSPHRASE:-}" ]]; then
    args+=(--pinentry-mode loopback --passphrase-fd 0)
    printf '%s\n' "$ARCH_REPO_SIGNING_PASSPHRASE" | gpg "${args[@]}" "$@"
  else
    gpg "${args[@]}" "$@"
  fi
}

sign_file() {
  gpg_sign --detach-sign "$1"
}

# Package identities allowlisted for one format, one per line.
format_packages() {
  jq -r --arg format "$1" \
    '.packages | to_entries[] | select((.value.formats // ["arch"]) | index($format)) | .key' \
    "$PACKAGE_CONFIG"
}

format_value() {
  jq -er --arg format "$1" --arg field "$2" '.formats[$format][$field]' "$REPOSITORY_CONFIG"
}

# Writes the upload plan the publish workflow follows into "$output/.publish":
# new immutable objects first, then the mutable files in each group in order
# (index last), and the stored objects that the new tree no longer has.
# Paths are relative to the format's root. Usage:
#   write_publication_plan <state> <output> <recovery> <metadata> <index>
# where each of the last three is a newline-separated list.
write_publication_plan() {
  local state="$1" output="$2" recovery="$3" metadata="$4" index="$5"
  local plan="$output/.publish" mutable file
  mkdir -p "$plan"
  mutable="$(printf '%s\n%s\n%s\n' "$recovery" "$metadata" "$index" | sed '/^$/d' | sort -u)"
  : > "$plan/immutable"
  : > "$plan/prune"
  while IFS= read -r file; do
    grep -qxF -- "$file" <<< "$mutable" && continue
    [[ -e "$state/$file" ]] || printf '%s\n' "$file" >> "$plan/immutable"
  done < <(cd "$output" && find . -path ./.publish -prune -o -type f -print | sed 's|^\./||' | sort)
  while IFS= read -r file; do
    [[ -e "$output/$file" ]] || printf '%s\n' "$file" >> "$plan/prune"
  done < <(cd "$state" && find . -type f -print | sed 's|^\./||' | sort)
  printf '%s\n' "$recovery" | sed '/^$/d' > "$plan/recovery"
  printf '%s\n' "$metadata" | sed '/^$/d' > "$plan/metadata"
  printf '%s\n' "$index" | sed '/^$/d' > "$plan/index"
  while IFS= read -r file; do
    validate_object_key "$file" || {
      printf 'Unsafe object key in publication plan: %s\n' "$file" >&2
      exit 1
    }
  done < <(cat "$plan/immutable" "$plan/prune" "$plan/recovery" "$plan/metadata" "$plan/index")
}

# Writes recovery/previous.json from the stored current manifest, then a new
# signed recovery/current.json listing every package file in the tree.
# Entries come from a TSV of name, version, arch, path and active.
write_package_manifest() {
  local format="$1" state="$2" output="$3" entries="$4"
  local architecture provenance_manifest packages='[]'
  local name version arch path active source_repository source_sha retained_sha entry
  architecture="$(format_value "$format" architecture)"
  mkdir -p "$output/recovery"
  if [[ -s "$state/recovery/current.json" ]]; then
    cp "$state/recovery/current.json" "$output/recovery/previous.json"
    cp "$state/recovery/current.json.sig" "$output/recovery/previous.json.sig"
  fi
  provenance_manifest="${ARCH_REPO_PROVENANCE_MANIFEST:-$state/recovery/current.json}"
  while IFS=$'\t' read -r name version arch path active; do
    source_repository="$(jq -r --arg name "$name" '.packages[$name].repository' "$PACKAGE_CONFIG")"
    source_sha="${ARCH_REPO_SOURCE_SHA:-0000000000000000000000000000000000000000}"
    if [[ -s "$provenance_manifest" ]]; then
      retained_sha="$(jq -r --arg path "$path" \
        '.packages[] | select(.filename == $path) | .sourceSha' "$provenance_manifest")"
      [[ -z "$retained_sha" ]] || source_sha="$retained_sha"
      [[ "$source_repository" != null ]] || source_repository="$(jq -r --arg path "$path" \
        '.packages[] | select(.filename == $path) | .sourceRepository' "$provenance_manifest")"
    fi
    entry="$(jq -n \
      --arg name "$name" --arg version "$version" --arg arch "$arch" \
      --arg filename "$path" --arg sha256 "$(sha256_file "$output/$path")" \
      --arg sourceRepository "$source_repository" --arg sourceSha "$source_sha" \
      --argjson active "$active" \
      '{name:$name,version:$version,arch:$arch,filename:$filename,sha256:$sha256,active:$active,sourceRepository:$sourceRepository,sourceSha:$sourceSha}')"
    packages="$(jq -c --argjson entry "$entry" '. + [$entry]' <<< "$packages")"
  done < "$entries"
  jq -n \
    --arg repository "$(config_value '.repository')" --arg format "$format" \
    --arg architecture "$architecture" \
    --arg generatedAt "$(date --utc +%Y-%m-%dT%H:%M:%SZ)" \
    --arg workflowRun "${GITHUB_RUN_ID:-}" \
    --arg signingFingerprint "$(normalised_fingerprint)" \
    --argjson packages "$packages" \
    '{schemaVersion:1,repository:$repository,format:$format,architecture:$architecture,generatedAt:$generatedAt,workflowRun:(if $workflowRun == "" then null else $workflowRun end),signingFingerprint:$signingFingerprint,packages:$packages}' \
    > "$output/recovery/current.json"
  sign_file "$output/recovery/current.json"
}

verify_signature() {
  local output
  if ! output="$(gpg --batch --verify "$1" "$2" 2>&1)"; then
    printf '%s\n' "$output" >&2
    return 1
  fi
}

validate_object_key() {
  [[ "$1" =~ ^[A-Za-z0-9._+@/-]+$ && "$1" != /* && "$1" != *".."* ]]
}

sha256_file() {
  sha256sum "$1" | awk '{ print $1 }'
}
