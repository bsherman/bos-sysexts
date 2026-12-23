# SPDX-License-Identifier: Apache-2.0

set positional-arguments

export RELEASE_VERSION_PATTERN := '[0-9]+(\.[0-9]+)+\.r[0-9]+'
export IMAGE_TARGET_PATTERN := '-[0-9]+-(x86-64|arm64)\.raw$'

default:
    @just --list

# List the extension and architecture pairs to build locally or in CI.
targets:
    @printf '%s\n' \
        '1password-cli x86_64' \
        '1password-cli aarch64' \
        '1password-gui x86_64' \
        'dev x86_64' \
        'dev aarch64' \
        'debug x86_64' \
        'debug aarch64' \
        'tailscale x86_64' \
        'tailscale aarch64' \
        'snapraid x86_64' \
        'snapraid aarch64' \
        'mergerfs x86_64' \
        'mergerfs aarch64'

# Generate the GitHub Actions matrix from the supported targets.
ci-matrix:
    #!/usr/bin/env bash
    set -euo pipefail

    targets="$(just targets)"

    while read -r extension architecture; do
        case "${architecture}" in
            x86_64)
                runner=ubuntu-26.04
                ;;
            aarch64)
                runner=ubuntu-26.04-arm
                ;;
            *)
                printf 'No CI runner configured for %s (%s)\n' \
                    "${extension}" "${architecture}" >&2
                exit 1
                ;;
        esac

        jq -nc \
            --arg name "${extension}" \
            --arg arch "${architecture}" \
            --arg runner "${runner}" \
            '{name: $name, arch: $arch, runner: $runner}'
    done <<< "${targets}" | jq -cs '
        group_by(.name) | map({
            name: .[0].name,
            targets: ({include: map(del(.name))} | tojson)
        })'

# Two extensions that share a Fedora RPM must ship the same build of it.
check-rpm-locks:
    #!/usr/bin/env bash
    set -euo pipefail

    declare -A checksum_by_package=() lock_by_package=()
    for lock in */packages.*.lock; do
        # Each lock is named packages.<architecture>.lock.
        architecture=${lock##*/packages.}
        architecture=${architecture%.lock}

        while read -r checksum url || [[ -n "$checksum$url" ]]; do
            # A Fedora RPM is named <package>-<version>-<release>.<arch>.rpm.
            # Strip the last two dash-separated parts to get the package name.
            filename=${url##*/}
            package=${filename%-*-*}
            key="$architecture/$package"

            previous_checksum=${checksum_by_package[$key]:-}
            if [[ -n "$previous_checksum" && "$previous_checksum" != "$checksum" ]]; then
                printf '%s is pinned to different RPMs in %s and %s\n' \
                    "$key" "${lock_by_package[$key]}" "$lock" >&2
                exit 1
            fi
            checksum_by_package[$key]=$checksum
            lock_by_package[$key]=$lock
        done < <(tail -n +2 "$lock")
    done

# Build and verify one extension for the selected architecture.
build name arch=`uname -m`:
    #!/usr/bin/env bash
    set -euo pipefail

    extension=$1
    architecture=$2
    recipe_file="$(just extension-justfile "${extension}")"

    just --justfile "${recipe_file}" build "${architecture}"

# Verify an existing raw image.
verify name image:
    #!/usr/bin/env bash
    set -euo pipefail

    recipe_file="$(just extension-justfile "$1")"
    image_path="$(realpath -- "$2")"
    just --justfile "${recipe_file}" verify "${image_path}"

# Render the transfer definition consumed by updex catalog.
catalog name:
    #!/usr/bin/env bash
    set -euo pipefail

    recipe_file="$(just extension-justfile "$1")"
    just --justfile "${recipe_file}" catalog

# Print the path to upload, or nothing if the published revision is identical.
check-published name image:
    #!/usr/bin/env bash
    set -euo pipefail

    status=$(just image-status "$1" "$2")
    if [[ $status == new ]]; then
        printf '%s\n' "$2"
    else
        printf '%s already published with identical contents\n' "${2##*/}" >&2
    fi

# Publish new images, refresh the catalog and keep three images per target.
publish name images_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob
    export LC_ALL=C

    name=$1
    images=("$2/$name"-*.raw)
    image_pattern="^$name-$RELEASE_VERSION_PATTERN$IMAGE_TARGET_PATTERN"
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT

    # Validate the extension before making any writes to its release.
    just catalog "$name" > "$work/$name.conf"
    release_id=$(just release-id "$name")
    assets=$(just release-assets "$release_id")

    # Plan retention across both published and new images before uploading.
    while IFS=$'\t' read -r filename digest; do
        if [[ $filename =~ $image_pattern ]]; then
            printf '%s\t%s\n' "$filename" "$digest"
        fi
    done <<< "$assets" > "$work/published-images"
    cp "$work/published-images" "$work/candidates"

    for image in "${images[@]}"; do
        status=$(just image-status "$name" "$image" "$assets")
        if [[ $status == new ]]; then
            digest=$(sha256sum "$image")
            printf '%s\tsha256:%s\n' "${image##*/}" "${digest%% *}" >> "$work/candidates"
        fi
    done
    just images-to-keep "$work/candidates" > "$work/SHA256SUMS"
    if [[ ! -s "$work/SHA256SUMS" ]]; then
        printf 'No release images or build outputs for %s\n' "$name" >&2
        exit 1
    fi

    if [[ -z $release_id ]]; then
        gh release create "$name" --repo "$GITHUB_REPOSITORY" --latest=false \
            --title "$name" --notes "Rolling $name sysext release for updex."
    fi

    # Upload images before advertising them in SHA256SUMS.
    while read -r _checksum filename; do
        published=$(just asset-digest "$filename" <<< "$assets")
        if [[ -z $published ]]; then
            gh release upload "$name" "$2/$filename" --repo "$GITHUB_REPOSITORY"
        fi
    done < "$work/SHA256SUMS"

    # Always check the metadata, even when no images needed uploading.
    for filename in "$name.conf" SHA256SUMS; do
        published=$(just asset-digest "$filename" <<< "$assets")
        digest=$(sha256sum "$work/$filename")
        if [[ $published != "sha256:${digest%% *}" ]]; then
            gh release upload "$name" "$work/$filename" --repo "$GITHUB_REPOSITORY" --clobber
        fi
    done

    # Remove old images only after the manifest stops listing them.
    while IFS=$'\t' read -r filename digest; do
        if ! grep -Fxq "${digest#sha256:}  $filename" "$work/SHA256SUMS"; then
            gh release delete-asset "$name" "$filename" --repo "$GITHUB_REPOSITORY" --yes
        fi
    done < "$work/published-images"

[private]
image-status name image assets="-":
    #!/usr/bin/env bash
    set -euo pipefail

    name=$1
    image=$2
    filename=${image##*/}
    image_pattern="^$name-$RELEASE_VERSION_PATTERN$IMAGE_TARGET_PATTERN"
    if [[ ! -f $image || ! $filename =~ $image_pattern ]]; then
        printf 'Expected a built %s image, got %s\n' "$name" "$image" >&2
        exit 1
    fi

    assets=$3
    if [[ $assets == - ]]; then
        release_id=$(just release-id "$name")
        assets=$(just release-assets "$release_id")
    fi
    published=$(just asset-digest "$filename" <<< "$assets")
    if [[ -z $published ]]; then
        printf '%s\n' new
        exit 0
    fi

    digest=$(sha256sum "$image")
    if [[ $published != "sha256:${digest%% *}" ]]; then
        printf '%s already exists with different contents. Bump the recipe revision.\n' "$filename" >&2
        exit 1
    fi
    printf '%s\n' published

[private]
release-id name:
    #!/usr/bin/env bash
    set -euo pipefail

    gh api --paginate "repos/$GITHUB_REPOSITORY/releases?per_page=100" |
        jq -r --arg tag "$1" '.[] | select(.tag_name == $tag) | .id'

[private]
release-assets id:
    #!/usr/bin/env bash
    set -euo pipefail

    if [[ -n $1 ]]; then
        gh api --paginate "repos/$GITHUB_REPOSITORY/releases/$1/assets?per_page=100" \
            --jq '.[] | [.name, (.digest // "-")] | @tsv'
    fi

[private]
asset-digest name:
    #!/usr/bin/env bash
    set -euo pipefail

    while IFS=$'\t' read -r filename digest; do
        if [[ $filename == "$1" ]]; then
            printf '%s\n' "$digest"
            break
        fi
    done

# Write a SHA256SUMS manifest for the newest three images of each target.
[private]
images-to-keep candidates:
    #!/usr/bin/env bash
    set -euo pipefail
    export LC_ALL=C

    newest_first=$(sort -t $'\t' -k1,1Vr "$1")
    declare -A kept=()
    while IFS=$'\t' read -r filename digest; do
        [[ $filename =~ $IMAGE_TARGET_PATTERN ]] || continue
        target=${BASH_REMATCH[0]}
        count=${kept[$target]:-0}
        if (( count >= 3 )); then
            continue
        fi
        if [[ ! $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
            printf 'Missing SHA-256 digest for %s\n' "$filename" >&2
            exit 1
        fi
        printf '%s  %s\n' "${digest#sha256:}" "$filename"
        kept[$target]=$((count + 1))
    done <<< "$newest_first" | sort -k2

[private]
lint-recipe +args:
    #!/usr/bin/env bash
    set -euo pipefail
    just --dry-run "$@" 2>&1 | shellcheck --shell=bash -

# Check Justfile syntax and ShellCheck the release recipes.
lint:
    #!/usr/bin/env bash
    set -euo pipefail

    for file in */Justfile; do
        just --justfile "$file" --list >/dev/null
    done
    for recipe in release-id release-assets asset-digest images-to-keep; do
        just lint-recipe "$recipe" example
    done
    for recipe in check-published image-status publish; do
        just lint-recipe "$recipe" snapraid example
    done

[private]
extension-justfile name:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! just targets | cut -d ' ' -f 1 | grep -Fx -- "$1" >/dev/null; then
        printf 'Unknown extension: %s\n' "$1" >&2
        exit 1
    fi
    printf '%s/Justfile\n' "$1"
