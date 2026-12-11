#!/usr/bin/env bash
# Prepares the signed RPM repository tree under the rpm format's path.
# Runs in a disposable Fedora container: it imports the public key into the
# container's RPM database.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

for command in createrepo_c gpg jq rpm rpmkeys rpmsign sha256sum; do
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
root_path="$(format_value rpm path)"
architecture="$(format_value rpm architecture)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GNUPGHOME="$work/gnupg"
mkdir -m 0700 "$GNUPGHOME"
import_signing_key "$ARCH_REPO_SIGNING_KEY"
rpmkeys --import "$(public_key_file)"
fingerprint="$(normalised_fingerprint)"

state="$ARCH_REPO_STATE_DIR"
output="$ARCH_REPO_OUTPUT_DIR"
packages_dir="$output/$architecture"
mkdir -p "$state"
rm -rf "$output"
mkdir -p "$packages_dir"

shopt -s nullglob
for package_file in "$ARCH_REPO_CANDIDATE_DIR"/*.rpm; do
  filename="${package_file##*/}"
  [[ ! -e "$state/$architecture/$filename" ]] || {
    printf 'Immutable package filename already exists: %s\n' "$filename" >&2
    exit 1
  }
done
cp -a "$state/$architecture"/*.rpm "$packages_dir/" 2>/dev/null || true
cp -a "$ARCH_REPO_CANDIDATE_DIR"/*.rpm "$packages_dir/"

declare -A allowed=()
while IFS= read -r package; do
  allowed["$package"]=1
done < <(format_packages rpm)

declare -A package_names=() package_arches=() package_versions=()
for package_file in "$packages_dir"/*.rpm; do
  filename="${package_file##*/}"
  IFS=$'\t' read -r name arch version < <(rpm -qp --nosignature --nodigest \
    --qf '%{NAME}\t%{ARCH}\t%{EPOCHNUM}:%{VERSION}-%{RELEASE}\n' "$package_file")
  [[ "$name" != *-debuginfo && "$name" != *-debugsource ]] || {
    printf 'Debug package rejected: %s\n' "$filename" >&2
    exit 1
  }
  # Versions reach rpm's Lua comparison below, so only plain EVRs pass.
  [[ "$version" =~ ^[0-9]+:[A-Za-z0-9._+~^]+-[A-Za-z0-9._+~^]+$ ]] || {
    printf 'Unexpected package version: %s\n' "$version" >&2
    exit 1
  }
  [[ -n "${allowed[$name]:-}" || ! -e "$ARCH_REPO_CANDIDATE_DIR/$filename" ]] || {
    printf 'Unexpected package identity: %s\n' "$name" >&2
    exit 1
  }
  [[ "$arch" == "$architecture" || "$arch" == noarch ]] || {
    printf 'Unexpected architecture: %s\n' "$arch" >&2
    exit 1
  }
  package_names["$package_file"]="$name"
  package_arches["$package_file"]="$arch"
  package_versions["$package_file"]="$version"
done

newer_version() {
  [[ "$(rpm --eval "%{lua: print(rpm.vercmp('$1', '$2'))}")" -gt 0 ]]
}

# The retained versions of each allowlisted package stay listed, so dnf can
# downgrade. One more stays unlisted, so the previous manifest can still be
# recovered; older ones leave the tree. Packages no longer allowlisted stay
# as unlisted recovery material.
declare -A active=()
while IFS= read -r name; do
  selected=()
  for package_file in "$packages_dir"/*.rpm; do
    [[ "${package_names[$package_file]:-}" == "$name" ]] || continue
    inserted=false
    for index in "${!selected[@]}"; do
      if newer_version "${package_versions[$package_file]}" \
        "${package_versions[${selected[$index]}]}"; then
        selected=("${selected[@]:0:$index}" "$package_file" "${selected[@]:$index}")
        inserted=true
        break
      fi
    done
    [[ "$inserted" == true ]] || selected+=("$package_file")
  done
  for index in "${!selected[@]}"; do
    if (( index < retained )); then
      active["${selected[$index]}"]=1
    elif (( index > retained )); then
      rm -f "${selected[$index]}"
    fi
  done
done < <(format_packages rpm)

signed_by_repository_key() {
  rpmkeys --define '_pkgverify_level all' --checksig "$1" >/dev/null 2>&1
}

passphrase_args=()
if [[ -n "${ARCH_REPO_SIGNING_PASSPHRASE:-}" ]]; then
  printf '%s\n' "$ARCH_REPO_SIGNING_PASSPHRASE" > "$work/passphrase"
  passphrase_args=(--define "_gpg_sign_cmd_extra_args --pinentry-mode loopback --passphrase-file $work/passphrase")
fi
for package_file in "$ARCH_REPO_CANDIDATE_DIR"/*.rpm; do
  package_file="$packages_dir/${package_file##*/}"
  [[ -e "$package_file" ]] || continue
  # A recovered package is already signed; signing it again would change the
  # bytes behind an immutable URL.
  signed_by_repository_key "$package_file" && continue
  rpmsign --define "_gpg_name $fingerprint" "${passphrase_args[@]}" \
    --addsign "$package_file" >/dev/null
done
rm -f "$work/passphrase"
for package_file in "$packages_dir"/*.rpm; do
  signed_by_repository_key "$package_file" || {
    printf 'Package is not signed by the repository key: %s\n' "${package_file##*/}" >&2
    exit 1
  }
done

: > "$work/pkglist"
for package_file in "$packages_dir"/*.rpm; do
  [[ -n "${active[$package_file]:-}" ]] && printf '%s\n' "${package_file##*/}" >> "$work/pkglist"
done
createrepo_c --quiet --general-compress-type gz --pkglist "$work/pkglist" "$packages_dir"
gpg_sign --detach-sign --armor --output "$packages_dir/repodata/repomd.xml.asc" \
  "$packages_dir/repodata/repomd.xml"

cat > "$output/$repository.repo" << EOF
[$repository]
name=$repository
baseurl=https://$hostname/$root_path/\$basearch
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://$hostname/timmo-arch-repo.asc
metadata_expire=1h
EOF

entries="$work/entries"
: > "$entries"
for package_file in "$packages_dir"/*.rpm; do
  is_active=false
  [[ -z "${active[$package_file]:-}" ]] || is_active=true
  # Stored packages no longer allowlisted keep their identity from the RPM.
  name="${package_names[$package_file]}"
  printf '%s\t%s\t%s\t%s\t%s\n' "$name" "${package_versions[$package_file]}" \
    "${package_arches[$package_file]}" "$architecture/${package_file##*/}" "$is_active" >> "$entries"
done
write_package_manifest rpm "$state" "$output" "$entries"

write_publication_plan "$state" "$output" \
  "$(printf '%s\n' recovery/current.json recovery/current.json.sig recovery/previous.json recovery/previous.json.sig)" \
  "$repository.repo" \
  "$(printf '%s\n' "$architecture/repodata/repomd.xml" "$architecture/repodata/repomd.xml.asc")"

printf 'Prepared RPM publication tree: %s\n' "$output"
