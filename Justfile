# SPDX-License-Identifier: Apache-2.0

set positional-arguments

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

# Print a published asset's digest, or nothing if the asset is new.
published-digest extension artifact:
    #!/usr/bin/env bash
    set -euo pipefail

    releases="repos/${GITHUB_REPOSITORY}/releases"
    release_id=$(gh api --paginate "$releases?per_page=100" |
        jq -r --arg tag "$1" '.[] | select(.tag_name == $tag) | .id')
    if [[ -n $release_id ]]; then
        gh api --paginate "$releases/$release_id/assets?per_page=100" |
            jq -r --arg name "$2" '.[] | select(.name == $name) | .digest // "-"'
    fi

[private]
extension-justfile name:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! just targets | cut -d ' ' -f 1 | grep -Fx -- "$1" >/dev/null; then
        printf 'Unknown extension: %s\n' "$1" >&2
        exit 1
    fi
    printf '%s/Justfile\n' "$1"
