# SPDX-License-Identifier: Apache-2.0

set positional-arguments

default:
    @just --list

# List the extension and architecture pairs to build locally or in CI.
targets:
    @printf '%s\n' \
        '1password-cli x86_64' \
        '1password-cli aarch64' \
        '1password-gui x86_64'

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
    done <<< "${targets}" | jq -cs '{include: .}'

# Build and verify one extension for the selected architecture.
build name arch=`uname -m` base_id="":
    #!/usr/bin/env bash
    set -euo pipefail

    extension=$1
    architecture=$2
    reference_image_id=$3
    recipe_file="$(just extension-justfile "${extension}")"

    just --justfile "${recipe_file}" build "${architecture}" "${reference_image_id}"

# Report the artifact name and build-input hash for the reference image.
build-inputs name arch=`uname -m`:
    #!/usr/bin/env bash
    set -euo pipefail

    recipe_file="$(just extension-justfile "$1")"
    just --justfile "${recipe_file}" build-inputs "$2"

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

# Decide whether a scheduled build needs to run.
build-needed extension artifact receipt cache_hit="false":
    #!/usr/bin/env bash
    set -euo pipefail

    extension=$1
    artifact=$2
    receipt=$3
    cache_hit=$4

    finish() {
        local skip=$1
        local reason=$2

        printf '%s: %s\n' "${artifact}" "${reason}" >&2
        printf 'skip=%s\n' "${skip}" >> "${GITHUB_OUTPUT:-/dev/stdout}"
        exit 0
    }

    # A cached build still needs to run if there is no image to publish.
    releases="repos/${GITHUB_REPOSITORY}/releases"
    release_id="$(
        gh api --paginate "${releases}" \
            --jq '.[] | [.tag_name, .id] | @tsv' |
            awk -F '\t' -v tag="${extension}" '$1 == tag { print $2 }'
    )"
    if [[ -z "${release_id}" ]]; then
        finish false "no rolling release yet"
    fi

    published_digest="$(
        gh api --paginate "${releases}/${release_id}/assets" \
            --jq '.[] | [.name, (.digest // "-")] | @tsv' |
            awk -F '\t' -v name="${artifact}" '$1 == name { print $2 }'
    )"
    if [[ -z "${published_digest}" ]]; then
        finish false "image is missing from the release"
    fi

    if [[ "${cache_hit}" == true && -r "${receipt}" ]]; then
        verified_digest="$(< "${receipt}")"
        if [[ "${published_digest}" == "${verified_digest}" ]]; then
            finish true "verified image already published"
        fi
    fi

    # A versioned asset is immutable, even if its inputs have changed.
    echo "::warning::${artifact} does not match a verified build for these inputs." \
        "Bump the recipe revision to publish a replacement." >&2
    finish true "release already contains this revision"

[private]
extension-justfile name:
    #!/usr/bin/env bash
    case "$1" in
        1password-cli | 1password-gui)
            printf '%s/Justfile\n' "$1"
            ;;
        *)
            printf 'Unknown extension: %s\n' "$1" >&2
            exit 1
            ;;
    esac
