# SPDX-License-Identifier: Apache-2.0

set positional-arguments

export RELEASE_VERSION_PATTERN := '[0-9]+(\.[0-9]+)+-[1-9][0-9]*(\.fc[0-9]+)?(\.[1-9][0-9]*)?'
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

# Describe each extension once and validate that its components are available.
[private]
deployments:
    #!/usr/bin/env bash
    set -euo pipefail

    targets=$(just targets)
    extensions=$(cut -d ' ' -f1 <<< "$targets" | sort -u)
    for extension in $extensions; do
        deployment=$(env -u components -u component_only -u require_ucore_level -u release_id \
            just --justfile "$extension/Justfile" deployment)
        architectures=$(grep -F "$extension " <<< "$targets" | cut -d ' ' -f2 | jq -R . | jq -s .)
        jq -c --argjson architectures "$architectures" '. + {architectures: $architectures}' <<< "$deployment"
    done | jq -es '
        INDEX(.name) as $extensions |
        if all(.[]; . as $extension |
            all(.components[]; $extensions[.] as $component |
                $component != null and $component.name != $extension.name and
                $component.target == $extension.target and ($component.components | length == 0) and
                ($extension.architectures - $component.architectures | length == 0)))
        then .
        else error("Components must exist, have no components of their own, and support the same target and architectures")
        end'

# Generate the GitHub Actions matrices in publish order.
ci-matrix group="all":
    #!/usr/bin/env bash
    set -euo pipefail

    just deployments | jq -c --arg group "$1" '
        [.[].components[]] as $components |
        map(.name as $name |
            select($group == "all" or
                ($group == "component" and ($components | index($name) != null)) or
                ($group == "dependent" and (.components | length > 0)) or
                ($group == "standalone" and (.components | length == 0) and ($components | index($name) == null))) |
            {name, targets: ({include: [.architectures[] |
                {arch: ., runner: (if . == "x86_64" then "ubuntu-26.04"
                    elif . == "aarch64" then "ubuntu-26.04-arm"
                    else error("Unknown architecture: " + .) end)}]} | tojson)}
        )'

# Render disabled feature definitions and their transfers into a new directory.
features destination target="ucore-nano":
    #!/usr/bin/env bash
    set -euo pipefail

    destination=$1
    target=$2
    case "$target" in
        ucore-nano | bazzite) ;;
        *) printf 'Unknown deploy target: %s\n' "$target" >&2; exit 1 ;;
    esac
    definitions=$(just deployments | jq -r --arg target "$target" '
        map(select(.target == $target)) as $extensions |
        $extensions[] | .name as $name |
        [$name, (if .component_only then "no" else "yes" end),
            ([$extensions[] | select((.components | index($name)) != null) | .name] | join(" "))] | @tsv')
    mkdir -- "$destination"
    while IFS=$'\t' read -r extension selectable dependents; do
        [[ -n $extension ]] || continue
        if [[ $selectable == yes ]]; then
            printf '[Feature]\nDescription=%s sysext\nEnabled=false\n' "$extension" > "$destination/$extension.feature"
            dependents="$extension${dependents:+ $dependents}"
        fi
        if [[ -n $dependents ]]; then
            just --justfile "$extension/Justfile" transfer "$dependents" > "$destination/$extension.transfer"
        fi
    done <<< "$definitions"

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
    export LC_ALL=C

    name=$1
    images_dir=$2
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT

    # Validate the extension before making any writes to its release.
    just catalog "$name" > "$work/$name.conf"
    release_id=$(just release-id "$name")
    assets=$(just release-assets "$release_id")

    # Check every architecture before touching the release.
    just release-images "$name" <<< "$assets" > "$work/candidates"
    just release-builds "$name" "$images_dir" "$assets" >> "$work/candidates"
    just images-to-keep "$work/candidates" > "$work/planned"

    if [[ -z $release_id ]]; then
        gh release create "$name" --repo "$GITHUB_REPOSITORY" --draft --latest=false \
            --title "$name" --notes "Rolling $name sysext release for updex."
        release_id=$(just wait-for-release "$name")
        : "${release_id:?Could not find the draft release}"
    fi

    # An old rerun must not upload images that would immediately be pruned.
    while read -r _checksum filename; do
        published=$(just asset-digest "$filename" <<< "$assets")
        # GitHub can leave an empty asset after a failed upload.
        if [[ $published == starter ]]; then
            gh release delete-asset "$name" "$filename" --repo "$GITHUB_REPOSITORY" --yes
        fi
        if [[ -z $published || $published == starter ]]; then
            gh release upload "$name" "$images_dir/$filename" --repo "$GITHUB_REPOSITORY"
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

    # Always check the metadata, even when no images needed uploading.
    for filename in "$name.conf" SHA256SUMS; do
        published=$(just asset-digest "$filename" <<< "$assets")
        digest=$(sha256sum "$work/$filename")
        if [[ $published != "sha256:${digest%% *}" ]]; then
            gh release upload "$name" "$work/$filename" --repo "$GITHUB_REPOSITORY" --clobber
        fi
    done

    # Remove old images only after the manifest stops listing them.
    cut -f1 "$work/published-images" | sort > "$work/published-names"
    cut -d ' ' -f3 "$work/SHA256SUMS" | sort > "$work/retained-names"
    comm -23 "$work/published-names" "$work/retained-names" > "$work/old-images"
    while IFS= read -r filename; do
        gh release delete-asset "$name" "$filename" --repo "$GITHUB_REPOSITORY" --yes
    done < "$work/old-images"

    draft=$(gh api "repos/$GITHUB_REPOSITORY/releases/$release_id" --jq '.draft')
    if [[ $draft == true ]]; then
        gh release edit "$name" --repo "$GITHUB_REPOSITORY" --draft=false --latest=false
    fi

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
                printf '%s does not match the verified build checksum\n' "$filename" >&2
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
wait-for-release name:
    #!/usr/bin/env bash
    set -euo pipefail

    for delay in 0 1 2 4 8; do
        if (( delay > 0 )); then
            sleep "$delay"
        fi
        release_id=$(just release-id "$1")
        if [[ -n $release_id ]]; then
            printf '%s\n' "$release_id"
            exit 0
        fi
    done
    printf 'Draft release %s did not appear in the release list\n' "$1" >&2
    exit 1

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

[private]
extension-justfile name:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! just targets | cut -d ' ' -f 1 | grep -Fx -- "$1" >/dev/null; then
        printf 'Unknown extension: %s\n' "$1" >&2
        exit 1
    fi
    printf '%s/Justfile\n' "$1"
