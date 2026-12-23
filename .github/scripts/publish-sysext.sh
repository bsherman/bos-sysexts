#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob
export LC_ALL=C

name=$1
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
releases="repos/$GITHUB_REPOSITORY/releases"
version_pattern='[0-9]+(\.[0-9]+)+\.r[0-9]+'
image_pattern="^${name}-${version_pattern}-([0-9]+)-(x86-64|arm64)\.raw$"
images=(dist/"$name"-*.raw)

if ! gh release view "$name" >/dev/null 2>&1; then
    # If there were no new images, the release should already exist.
    if (( ${#images[@]} == 0 )); then
        printf 'No release or build outputs for %s\n' "$name" >&2
        exit 1
    fi
    gh release create "$name" --latest=false --title "$name" \
        --notes "Rolling $name sysext release for updex."
fi
release_id=$(gh api "$releases/tags/$name" --jq '.id')
gh api --paginate "$releases/$release_id/assets" \
    --jq '.[] | [.name, (.digest // "-")] | @tsv' > "$work/assets"

declare -A release_digests=() image_targets=() retained_images=()
while IFS=$'\t' read -r filename digest; do
    release_digests["$filename"]=$digest
    if [[ $filename =~ $image_pattern ]]; then
        image_targets["$filename"]="${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    fi
done < "$work/assets"

for image in "${images[@]}"; do
    filename=${image##*/}
    if [[ ! $filename =~ $image_pattern ]]; then
        printf 'Unexpected image filename: %s\n' "$filename" >&2
        exit 1
    fi
    image_targets["$filename"]="${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"

    # Another run may have published the image while this one was building.
    if [[ -v 'release_digests[$filename]' ]]; then
        digest=$(sha256sum "$image")
        if [[ ${release_digests[$filename]} != "sha256:${digest%% *}" ]]; then
            printf '::error::%s already exists with different contents. Bump the recipe revision.\n' "$filename"
            exit 1
        fi
    fi
done

# Sort newest first within each Fedora version and architecture.
for filename in "${!image_targets[@]}"; do
    printf '%s %s\n' "${image_targets[$filename]}" "$filename"
done |
    sort -k1,1 -k2,2 -k3,3Vr |
    awk '++count[$1 FS $2] <= 3 { print $3 }' |
    sort > "$work/retain"

# Upload new images before adding them to the checksum manifest.
: > "$work/SHA256SUMS"
while IFS= read -r filename; do
    retained_images["$filename"]=1
    if [[ ! -v 'release_digests[$filename]' ]]; then
        image="dist/$filename"
        digest=$(sha256sum "$image")
        release_digests["$filename"]="sha256:${digest%% *}"
        gh release upload "$name" "$image"
    fi

    digest=${release_digests[$filename]}
    if [[ ! $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
        printf 'Missing GitHub SHA-256 digest for %s\n' "$filename" >&2
        exit 1
    fi
    printf '%s  %s\n' "${digest#sha256:}" "$filename" >> "$work/SHA256SUMS"
done < "$work/retain"

# Only update release metadata when it changes. Doing this even on runs with
# no new images also repairs a previous publish interrupted after uploading.
just catalog "$name" > "$work/$name.conf"
for filename in "$name.conf" SHA256SUMS; do
    digest=$(sha256sum "$work/$filename")
    if [[ ${release_digests[$filename]:-} != "sha256:${digest%% *}" ]]; then
        gh release upload "$name" --clobber "$work/$filename"
    fi
done

# Remove old images only after the manifest stops listing them.
for filename in "${!release_digests[@]}"; do
    if [[ $filename =~ $image_pattern && ! -v 'retained_images[$filename]' ]]; then
        gh release delete-asset "$name" "$filename" --yes
    fi
done
