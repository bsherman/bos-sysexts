# SPDX-License-Identifier: Apache-2.0

set positional-arguments

export RELEASE_VERSION_PATTERN := '[0-9]+(\.[0-9]+)+-[1-9][0-9]*(\.fc[0-9]+)?(\.[1-9][0-9]*)?'
export IMAGE_TARGET_PATTERN := '-[0-9]+-(x86-64|arm64)\.raw$'

default:
    @just --list

# List the extension and architecture pairs to build locally or in CI.
targets:
    #!/usr/bin/env bash
    set -euo pipefail

    grep -v '^#' extensions.list | while read -r extension architectures _; do
        for architecture in ${architectures//,/ }; do
            printf '%s %s\n' "$extension" "$architecture"
        done
    done

# Generate a GitHub Actions matrix. Extensions that need another sysext get
# their own matrix, so CI can publish them after it.
ci-matrix dependent="no":
    #!/usr/bin/env bash
    set -euo pipefail

    targets="$(just targets)"

    while read -r extension architecture; do
        needs_sysext=no
        if grep -q '^export required_sysexts' "$extension/Justfile"; then
            needs_sysext=yes
        fi
        [[ $needs_sysext == "$1" ]] || continue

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
check-rpm-locks extension="":
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob

    extension=$1
    locks=(*/packages.*.lock)
    if [[ -n $extension ]]; then
        # Record this extension's packages first, then compare the other locks.
        locks=("$extension"/packages.*.lock "${locks[@]}")
    fi
    declare -A checksum_by_package=() lock_by_package=()
    for lock in "${locks[@]}"; do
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
            if [[ -n $extension && ${lock%%/*} != "$extension" ]]; then
                continue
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

# Check dev and debug against the larger uCore images, or against the ones given.
check-images name arch *images:
    #!/usr/bin/env bash
    set -euo pipefail

    recipe_file=$(just extension-justfile "$1")
    just --justfile "$recipe_file" check-images "${@:2}"

# Resolve and verify a Fedora RPM lock against the extension's nano reference.
lock-rpms name arch:
    #!/usr/bin/env bash
    set -euo pipefail

    recipe_file=$(just extension-justfile "$1")
    just --justfile "$recipe_file" lock-rpms "$2"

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

# Publish new images, sign the catalog and keep three images per target.
publish name images_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    export LC_ALL=C

    name=$1
    images_dir=$2
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT

    # Try the key first, so a bad one stops the run before any write.
    export GNUPGHOME="$work/gnupg"
    mkdir -m 0700 "$GNUPGHOME"
    if ! gpg --batch --import <<< "${SYSEXT_SIGNING_KEY:-}" ||
        ! gpg --batch --pinentry-mode error --detach-sign <<< test > /dev/null; then
        printf 'Cannot sign. Set SYSEXT_SIGNING_KEY in the sysext-signing environment to an armored, unexpired private key without a passphrase.\n' >&2
        exit 1
    fi

    retry() {
        for delay in 5 15 0; do
            "$@" && return
            sleep "$delay"
        done
        return 1
    }

    # Validate the extension before making any writes to its release.
    just catalog "$name" > "$work/$name.conf"
    release_id=$(just release-id "$name")
    assets=$(just release-assets "$release_id")

    # Check every architecture before touching the release.
    just release-images "$name" <<< "$assets" > "$work/candidates"
    trusted=("$images_dir"/*.sha256 trusted-images.sha256)
    for filename in SHA256SUMS SHA256SUMS.gpg; do
        if [[ $(just asset-digest "$filename" <<< "$assets") == sha256:* ]]; then
            gh release download "$name" --repo "$GITHUB_REPOSITORY" \
                --pattern "$filename" --dir "$work/published"
        fi
    done
    if gpg --batch --verify "$work/published/SHA256SUMS.gpg" "$work/published/SHA256SUMS"; then
        trusted+=("$work/published/SHA256SUMS")
    fi
    just check-trusted "$name" "$assets" "${trusted[@]}"
    just release-builds "$name" "$images_dir" "$assets" >> "$work/candidates"
    just check-required-sysexts "$name" "$images_dir"
    just images-to-keep "$work/candidates" > "$work/planned"

    if [[ -z $release_id ]]; then
        # A new draft may not show up in the release list yet.
        release_id=$(gh api --method POST "repos/$GITHUB_REPOSITORY/releases" \
            -f tag_name="$name" -f name="$name" \
            -f body="Rolling $name sysext release for updex." \
            -F draft=true -f make_latest=false --jq '.id')
        if [[ ! $release_id =~ ^[0-9]+$ ]]; then
            printf 'GitHub did not return a release ID for %s\n' "$name" >&2
            exit 1
        fi
    fi

    # An old rerun must not upload images that would immediately be pruned.
    while read -r _checksum filename; do
        published=$(just asset-digest "$filename" <<< "$assets")
        # GitHub can leave an empty asset after a failed upload. Clobber replaces it.
        if [[ -z $published || $published == starter ]]; then
            retry gh release upload "$name" "$images_dir/$filename" --repo "$GITHUB_REPOSITORY" --clobber
        fi
    done < "$work/planned"

    # Generate the manifest from GitHub's completed assets and their digests.
    assets=$(just release-assets "$release_id")
    just release-images "$name" <<< "$assets" > "$work/published-images"
    just images-to-keep "$work/published-images" > "$work/SHA256SUMS"
    if ! cmp -s "$work/planned" "$work/SHA256SUMS"; then
        printf 'Release images for %s do not match the publish plan\n' "$name" >&2
        exit 1
    fi

    # Sign an unchanged list exactly as it is, whatever its order or format.
    if sed 's/ \*/  /' "$work/published/SHA256SUMS" | sort -u | cmp -s - <(sort "$work/planned"); then
        cp "$work/published/SHA256SUMS" "$work/SHA256SUMS"
    fi

    # Signatures differ on every run, so keep the published one while it is valid.
    # Otherwise remove it first, so it never sits next to checksums it does not match.
    if gpg --batch --verify "$work/published/SHA256SUMS.gpg" "$work/SHA256SUMS"; then
        cp "$work/published/SHA256SUMS.gpg" "$work/SHA256SUMS.gpg"
    else
        gpg --batch --output "$work/SHA256SUMS.gpg" --detach-sign "$work/SHA256SUMS"
        if [[ -n $(just asset-digest SHA256SUMS.gpg <<< "$assets") ]]; then
            retry gh release delete-asset "$name" SHA256SUMS.gpg --repo "$GITHUB_REPOSITORY" --yes
        fi
    fi

    # Always check the metadata, even when no images needed uploading.
    for filename in "$name.conf" SHA256SUMS SHA256SUMS.gpg; do
        published=$(just asset-digest "$filename" <<< "$assets")
        digest=$(sha256sum "$work/$filename")
        if [[ $published != "sha256:${digest%% *}" ]]; then
            retry gh release upload "$name" "$work/$filename" --repo "$GITHUB_REPOSITORY" --clobber
        fi
    done

    # Remove old images only after the manifest stops listing them.
    cut -f1 "$work/published-images" | sort > "$work/published-names"
    cut -d ' ' -f3 "$work/planned" | sort > "$work/retained-names"
    comm -23 "$work/published-names" "$work/retained-names" > "$work/old-images"
    while IFS= read -r filename; do
        retry gh release delete-asset "$name" "$filename" --repo "$GITHUB_REPOSITORY" --yes
    done < "$work/old-images"

    draft=$(gh api "repos/$GITHUB_REPOSITORY/releases/$release_id" --jq '.draft')
    if [[ $draft == true ]]; then
        gh release edit "$name" --repo "$GITHUB_REPOSITORY" --draft=false --latest=false
    fi

# Stop unless the trusted checksum files list every image on the release, even
# one whose name we no longer publish. Ignore unfinished uploads.
[private]
check-trusted name assets +trusted:
    #!/usr/bin/env bash
    set -euo pipefail

    untraced=$(awk -F '\tsha256:' '/\.raw\t/ && !/\tstarter$/ { print $2 "  " $1 }' <<< "$2" |
        sort | comm -23 - <(sed 's/ \*/  /' "${@:3}" | sort))
    if [[ -n $untraced ]]; then
        cat >&2 <<EOF
    Not publishing $1. This run did not build these images on its release, no valid
    signature covers them, and trusted-images.sha256 does not list them:

    $untraced

    Compare each checksum with the run on main that built the image:

      gh run list --repo $GITHUB_REPOSITORY --workflow build.yml --branch main --event push
      gh run download <run-id> --repo $GITHUB_REPOSITORY --pattern '$1-*' --dir <empty-dir>
      cat <empty-dir>/*/*.sha256

    If it matches, add its line above to trusted-images.sha256 on main. If not, see
    "When publishing stops" in README.md.
    EOF
        exit 1
    fi

# Stop if the public release of a sysext this one needs lacks the current version.
[private]
check-required-sysexts name images_dir:
    #!/usr/bin/env bash
    set -euo pipefail

    required=$(just --justfile "$1/Justfile" --dump --dump-format json |
        jq -r '.assignments.required_sysexts.value // empty')
    for sysext in $required; do
        version=$(just --justfile "$sysext/Justfile" image-version)
        # Keep images that SHA256SUMS lists correctly. Drafts have no tags endpoint.
        available=$(comm -12 \
            <(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$sysext" \
                --jq '.assets[] | "\(.digest // "" | ltrimstr("sha256:"))  \(.name)"' | sort) \
            <(gh release download "$sysext" --repo "$GITHUB_REPOSITORY" \
                --pattern SHA256SUMS --output - | sed 's/ \*/  /' | sort))
        while read -r target; do
            image="$sysext-$version$target"
            if [[ $available$'\n' != *"  $image"$'\n'* ]]; then
                printf 'Not publishing %s. It needs %s, which the public %s release does not have or list in SHA256SUMS. Publish %s first.\n' \
                    "$1" "$image" "$sysext" "$sysext" >&2
                exit 1
            fi
        done < <(grep -ohE -- "$IMAGE_TARGET_PATTERN" "$2"/*.sha256)
    done

[private]
release-images name:
    #!/usr/bin/env bash
    set -euo pipefail

    image_pattern="^$1-$RELEASE_VERSION_PATTERN$IMAGE_TARGET_PATTERN"
    while IFS=$'\t' read -r filename digest; do
        if [[ $filename =~ $image_pattern && $digest != starter ]]; then
            printf '%s\t%s\n' "$filename" "$digest"
        fi
    done

# Require a checksum from every build; list images missing from the release.
[private]
release-builds name images_dir assets:
    #!/usr/bin/env bash
    set -euo pipefail

    name=$1
    images_dir=$2
    assets=$3
    targets=$(just targets)
    while read -r extension arch; do
        [[ $extension == "$name" ]] || continue
        case "$arch" in
            x86_64) image_arch=x86-64 ;;
            aarch64) image_arch=arm64 ;;
            *) printf 'Unsupported architecture: %s\n' "$arch" >&2; exit 1 ;;
        esac
        receipt="$images_dir/$arch.sha256"
        image_pattern="^$name-$RELEASE_VERSION_PATTERN-[0-9]+-$image_arch\.raw$"
        if [[ ! -r $receipt ]] ||
            ! read -r checksum filename < "$receipt" ||
            [[ ! $checksum =~ ^[0-9a-f]{64}$ || ! $filename =~ $image_pattern ]]; then
            printf 'Missing or invalid build checksum: %s\n' "$receipt" >&2
            exit 1
        fi
        published=$(just asset-digest "$filename" <<< "$assets")
        case "$published" in
            "sha256:$checksum") ;;
            '' | starter)
                (cd "$images_dir" &&
                    printf '%s  %s\n' "$checksum" "$filename" | sha256sum --check --quiet)
                printf '%s\tsha256:%s\n' "$filename" "$checksum"
                ;;
            *)
                printf '%s does not match the verified build checksum. See "When publishing stops" in README.md.\n' "$filename" >&2
                exit 1
                ;;
        esac
    done <<< "$targets"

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
    if [[ -z $published || $published == starter ]]; then
        printf '%s\n' new
        exit 0
    fi

    digest=$(sha256sum "$image")
    if [[ $published != "sha256:${digest%% *}" ]]; then
        printf '%s already exists with different contents. Bump the recipe revision, or see "When publishing stops" in README.md if someone replaced it.\n' "$filename" >&2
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
            --jq '.[] | [.name, (if .state == "starter" then "starter" else .digest // "-" end)] | @tsv'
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

    filenames=$(cut -f1 "$1")
    targets=$(while IFS= read -r filename; do
        if [[ $filename =~ $IMAGE_TARGET_PATTERN ]]; then
            printf '%s\n' "${BASH_REMATCH[0]}"
        fi
    done <<< "$filenames" | sort -u)

    while IFS= read -r target; do
        [[ -n $target ]] || continue
        newest=$(grep -F -- "$target"$'\t' "$1" | sort -t $'\t' -k1,1Vr | sed -n '1,3p')
        while IFS=$'\t' read -r filename digest; do
            if [[ ! $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
                printf 'Missing SHA-256 digest for %s\n' "$filename" >&2
                exit 1
            fi
            printf '%s  %s\n' "${digest#sha256:}" "$filename"
        done <<< "$newest"
    done <<< "$targets" | sort -k2

[private]
lint-justfile file:
    #!/usr/bin/env bash
    set -euo pipefail

    file=$1
    just --justfile "$file" --fmt --check
    parsed=$(just --justfile "$file" --dump --dump-format json)
    # Just supplies these exports at runtime, outside the rendered recipe.
    exports=$(jq -r '.assignments[] | select(.export) | "export \(.name)=\"\""' <<< "$parsed")
    recipes=$(jq -r '.recipes[] |
        [.name, ([.parameters[] | select(.default == null and .kind != "star")] | length)] |
        @tsv' <<< "$parsed")

    while IFS=$'\t' read -r recipe required_args; do
        args=()
        for ((index = 0; index < required_args; index++)); do
            args+=(example)
        done
        rendered=$(just --justfile "$file" --dry-run "$recipe" "${args[@]}" 2>&1)
        if ! printf '%s\n%s\n' "$exports" "$rendered" | shellcheck --shell=bash -; then
            printf 'ShellCheck failed for %s: %s\n' "$file" "$recipe" >&2
            exit 1
        fi
    done <<< "$recipes"

# Lint the workflow YAML and shell recipes, including imported recipes.
lint:
    #!/usr/bin/env bash
    set -euo pipefail

    yamllint -s .github/workflows
    for file in Justfile */Justfile; do
        just lint-justfile "$file"
    done
    just check-feature-transfers

# Keep the checked-in updex transfers in sync with the catalog definitions.
[private]
check-feature-transfers:
    #!/usr/bin/env bash
    set -euo pipefail

    for transfer in sysupdate.bos.d/*.transfer; do
        filename=${transfer##*/}
        extension=${filename%.transfer}
        catalog=$(just catalog "$extension")
        transfer_without_features=$(sed '/^Features=/d' "$transfer")
        if ! diff -u --label "$extension.conf" --label "$transfer" \
            <(printf '%s\n' "$catalog") <(printf '%s\n' "$transfer_without_features"); then
            printf '%s must match its catalog definition apart from Features=\n' "$transfer" >&2
            exit 1
        fi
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
