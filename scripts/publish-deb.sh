#!/usr/bin/env bash
# Prepares the signed APT repository tree under the deb format's path.
# APT checks packages through the hashes in the signed Release file, so the
# packages themselves are not signed.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

for command in apt-ftparchive dpkg dpkg-deb gpg gzip jq sha256sum; do
  require_command "$command"
done
verify_public_key

: "${ARCH_REPO_CANDIDATE_DIR:?Set ARCH_REPO_CANDIDATE_DIR}"
: "${ARCH_REPO_STATE_DIR:?Set ARCH_REPO_STATE_DIR}"
: "${ARCH_REPO_OUTPUT_DIR:?Set ARCH_REPO_OUTPUT_DIR}"
: "${ARCH_REPO_SIGNING_KEY:?Set ARCH_REPO_SIGNING_KEY}"

repository="$(config_value '.repository')"
hostname="$(config_value '.hostname')"
retained="$(config_value '.retainedVersions')"
root_path="$(format_value deb path)"
suite="$(format_value deb suite)"
component="$(format_value deb component)"
architecture="$(format_value deb architecture)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GNUPGHOME="$work/gnupg"
mkdir -m 0700 "$GNUPGHOME"
import_signing_key "$ARCH_REPO_SIGNING_KEY"

state="$ARCH_REPO_STATE_DIR"
output="$ARCH_REPO_OUTPUT_DIR"
mkdir -p "$state"
rm -rf "$output"
mkdir -p "$output"

pool_path() {
  local name="$1" prefix="${1:0:1}"
  [[ "$name" != lib?* ]] || prefix="${name:0:4}"
  printf 'pool/%s/%s/%s\n' "$component" "$prefix" "$name"
}

shopt -s nullglob
declare -A candidates=()
for package_file in "$ARCH_REPO_CANDIDATE_DIR"/*.deb; do
  name="$(dpkg-deb --field "$package_file" Package)"
  path="$(pool_path "$name")/${package_file##*/}"
  [[ ! -e "$state/$path" ]] || {
    printf 'Immutable package filename already exists: %s\n' "$path" >&2
    exit 1
  }
  candidates["$path"]=1
done
if [[ -d "$state/pool" ]]; then
  cp -a "$state/pool" "$output/"
fi
for package_file in "$ARCH_REPO_CANDIDATE_DIR"/*.deb; do
  name="$(dpkg-deb --field "$package_file" Package)"
  mkdir -p "$output/$(pool_path "$name")"
  cp -a "$package_file" "$output/$(pool_path "$name")/"
done

declare -A allowed=()
while IFS= read -r package; do
  allowed["$package"]=1
done < <(format_packages deb)

declare -A package_names=() package_arches=() package_versions=()
while IFS= read -r path; do
  package_file="$output/$path"
  name="$(dpkg-deb --field "$package_file" Package)"
  arch="$(dpkg-deb --field "$package_file" Architecture)"
  version="$(dpkg-deb --field "$package_file" Version)"
  [[ "$name" != *-dbg && "$name" != *-dbgsym ]] || {
    printf 'Debug package rejected: %s\n' "$path" >&2
    exit 1
  }
  [[ "$path" == "$(pool_path "$name")/${path##*/}" ]] || {
    printf 'Package is outside its pool directory: %s\n' "$path" >&2
    exit 1
  }
  [[ -n "${allowed[$name]:-}" || -z "${candidates[$path]:-}" ]] || {
    printf 'Unexpected package identity: %s\n' "$name" >&2
    exit 1
  }
  [[ "$arch" == "$architecture" || "$arch" == all ]] || {
    printf 'Unexpected architecture: %s\n' "$arch" >&2
    exit 1
  }
  package_names["$path"]="$name"
  package_arches["$path"]="$arch"
  package_versions["$path"]="$version"
done < <(cd "$output" && find pool -type f -name '*.deb' -print 2>/dev/null | sort)

# The retained versions of each allowlisted package stay listed, so apt can
# install an earlier one. One more stays unlisted, so the previous manifest
# can still be recovered; older ones leave the tree. Packages no longer
# allowlisted stay as unlisted recovery material.
declare -A active=()
while IFS= read -r name; do
  selected=()
  for path in "${!package_names[@]}"; do
    [[ "${package_names[$path]}" == "$name" ]] || continue
    inserted=false
    for index in "${!selected[@]}"; do
      if dpkg --compare-versions "${package_versions[$path]}" gt \
        "${package_versions[${selected[$index]}]}"; then
        selected=("${selected[@]:0:$index}" "$path" "${selected[@]:$index}")
        inserted=true
        break
      fi
    done
    [[ "$inserted" == true ]] || selected+=("$path")
  done
  for index in "${!selected[@]}"; do
    if (( index < retained )); then
      active["${selected[$index]}"]=1
    elif (( index > retained )); then
      rm -f "$output/${selected[$index]}"
      unset "package_names[${selected[$index]}]"
    fi
  done
done < <(format_packages deb)

dist="dists/$suite"
binary="$dist/$component/binary-$architecture"
mkdir -p "$output/$binary"
(
  cd "$output"
  : > "$binary/Packages"
  while IFS= read -r path; do
    apt-ftparchive packages "$path" >> "$binary/Packages"
  done < <(printf '%s\n' "${!active[@]}" | sed '/^$/d' | sort)
  gzip -9nc "$binary/Packages" > "$binary/Packages.gz"
  apt-ftparchive \
    -o "APT::FTPArchive::Release::Origin=$repository" \
    -o "APT::FTPArchive::Release::Label=$repository" \
    -o "APT::FTPArchive::Release::Suite=$suite" \
    -o "APT::FTPArchive::Release::Codename=$suite" \
    -o "APT::FTPArchive::Release::Architectures=$architecture" \
    -o "APT::FTPArchive::Release::Components=$component" \
    release "$dist" > "$work/Release"
  mv "$work/Release" "$dist/Release"
)
gpg_sign --clearsign --output "$output/$dist/InRelease" "$output/$dist/Release"
gpg_sign --detach-sign --armor --output "$output/$dist/Release.gpg" "$output/$dist/Release"

cat > "$output/$repository.sources" << EOF
Types: deb
URIs: https://$hostname/$root_path
Suites: $suite
Components: $component
Architectures: $architecture
Signed-By: /etc/apt/keyrings/$repository.asc
EOF

entries="$work/entries"
: > "$entries"
while IFS= read -r path; do
  is_active=false
  [[ -z "${active[$path]:-}" ]] || is_active=true
  printf '%s\t%s\t%s\t%s\t%s\n' "${package_names[$path]}" "${package_versions[$path]}" \
    "${package_arches[$path]}" "$path" "$is_active" >> "$entries"
done < <(printf '%s\n' "${!package_names[@]}" | sed '/^$/d' | sort)
write_package_manifest deb "$state" "$output" "$entries"

write_publication_plan "$state" "$output" \
  "$(printf '%s\n' recovery/current.json recovery/current.json.sig recovery/previous.json recovery/previous.json.sig)" \
  "$(printf '%s\n' "$binary/Packages" "$binary/Packages.gz" "$repository.sources")" \
  "$(printf '%s\n' "$dist/Release" "$dist/Release.gpg" "$dist/InRelease")"

printf 'Prepared APT publication tree: %s\n' "$output"
