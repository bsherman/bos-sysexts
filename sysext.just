# SPDX-FileCopyrightText: Timothée Ravier <tim@siosm.fr>
# SPDX-License-Identifier: Apache-2.0 AND MIT
# RPM extraction and EROFS packaging adapted from fedora-sysexts/community's
# sysext.just (MIT).

set positional-arguments

export LC_ALL := "C"
export output_dir := justfile_directory() / "../dist"
export contexts_dir := "etc/selinux/targeted/contexts/files"

# Build and verify an image for the selected architecture.
build arch=`uname -m` base_id="":
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    reference_image_id=$2
    rpm_checksum="$(just rpm-checksum "${architecture}")"

    if [[ $EUID != 0 ]]; then
        printf 'Run with sudo or podman unshare\n' >&2
        exit 1
    fi

    cleanup() {
        if [[ -n ${container:-} ]]; then
            podman rm --force "$container" >/dev/null || true
        fi
        rm -rf -- "$work"
        if [[ -n ${staged_image:-} ]]; then
            rm -f -- "$staged_image"
        fi
    }

    work=$(mktemp -d)
    trap cleanup EXIT
    rootfs="${work}/rootfs"
    rpm_path="${work}/package.rpm"

    mkdir "${rootfs}"
    just download-rpm "${architecture}" "${rpm_checksum}" "${rpm_path}"
    just stage-rpm "${rpm_path}" "${rootfs}"
    just install-package "${rootfs}"

    # CI passes the image it inspected so a moving tag can't change the build.
    if [[ -z "${reference_image_id}" ]]; then
        reference_image_id="$(just pull-reference "${architecture}")"
    fi

    # Mount the reference image without running binaries from it.
    container="$(podman create "${reference_image_id}" true)"
    reference_root="$(podman mount "${container}")"
    target_info="$(just target-info "${architecture}" "${reference_root}")"
    read -r fedora_version image_arch <<< "${target_info}"

    # systemd-sysext uses these fields to decide whether to merge the image.
    metadata_dir="${rootfs}/usr/lib/extension-release.d"
    install -d "${metadata_dir}"
    printf '%s\n' 'ID=_any' \
        "VERSION_ID=${fedora_version}" "ARCHITECTURE=${image_arch}" \
        > "${metadata_dir}/extension-release.${name}"
    just check-tree "${rootfs}" "${reference_root}" "${work}/paths"

    image="${work}/${name}-${version}.r${revision}-${fedora_version}-${image_arch}.raw"
    just build-erofs "${rootfs}" "${reference_root}" "${image}"
    just verify "${image}"

    mkdir -p "$output_dir"
    output="$output_dir/${image##*/}"
    # Expose the image only after it has been verified and copied.
    staged_image=$(mktemp "$output_dir/.image.XXXXXXXX")
    install -m0644 "$image" "$staged_image"
    mv -f -- "$staged_image" "$output"
    printf '%s\n' "$output"

[private]
rpm-checksum arch:
    #!/usr/bin/env bash
    case "$1" in
        x86_64)
            rpm_checksum=${sha256_x86_64}
            ;;
        aarch64)
            rpm_checksum=${sha256_aarch64:-}
            ;;
        *)
            rpm_checksum=
            ;;
    esac

    if [[ -z "${rpm_checksum}" ]]; then
        printf '%s does not support %s\n' "$name" "$1" >&2
        exit 1
    fi
    printf '%s\n' "${rpm_checksum}"

[private]
pull-reference arch:
    #!/usr/bin/env bash
    case "$1" in
        x86_64)
            oci_arch=amd64
            ;;
        aarch64)
            oci_arch=arm64
            ;;
        *)
            exit 1
            ;;
    esac

    podman pull --arch "$oci_arch" --quiet "$target_image"

[private]
target-info arch base:
    #!/usr/bin/env bash
    set -euo pipefail

    case "$1" in
        x86_64)
            image_arch=x86-64
            ;;
        aarch64)
            image_arch=arm64
            ;;
        *)
            exit 1
            ;;
    esac

    reference_root=$2
    fedora_version="$(
        awk -F= '$1 == "VERSION_ID" { gsub(/"/, "", $2); print $2 }' \
            "${reference_root}/usr/lib/os-release"
    )"
    if [[ ! "${fedora_version}" =~ ^[0-9]+$ ]]; then
        printf 'Invalid Fedora VERSION_ID in %s: %s\n' \
            "${target_image}" "${fedora_version}" >&2
        exit 1
    fi

    printf '%s %s\n' "${fedora_version}" "${image_arch}"

# Fingerprint inputs that matter even when the reference image tag floats.
build-inputs arch=`uname -m`:
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    rpm_checksum="$(just rpm-checksum "${architecture}")"
    reference_image_id="$(just pull-reference "${architecture}")"
    container="$(podman create "${reference_image_id}" true)"
    trap 'podman rm --force "$container" >/dev/null' EXIT

    reference_root="$(podman mount "${container}")"
    target_info="$(just target-info "${architecture}" "${reference_root}")"
    read -r fedora_version image_arch <<< "${target_info}"
    artifact="${name}-${version}.r${revision}-${fedora_version}-${image_arch}.raw"

    # Hash the package recipe and overlay without depending on checkout mtimes.
    recipe_hashes="$(sha256sum Justfile ../sysext.just)"
    overlay_hash="$(
        tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - usr |
            sha256sum
    )"

    # A Fedora release change affects the artifact name. Policy changes can
    # affect the file labels even if the release stays the same.
    policy_hashes=$(
        set -e
        cd "${reference_root}/${contexts_dir}"

        sha256sum file_contexts
        for suffix in local homedirs subs subs_dist; do
            if [[ -f "file_contexts.${suffix}" ]]; then
                sha256sum "file_contexts.${suffix}"
            fi
        done
    )

    fingerprint="$(
        printf '%s\n' "${artifact}" "${rpm_checksum}" "${recipe_hashes}" \
            "${overlay_hash}" "${policy_hashes}" | sha256sum
    )"

    # Return the reference ID to CI, but don't hash it: routine base image
    # updates should not invalidate a verified build for the same inputs.
    printf 'base_id=%s\nartifact=%s\nfingerprint=%s\n' \
        "${reference_image_id}" "${artifact}" "${fingerprint%% *}"

[private]
download-rpm arch sha256 rpm:
    #!/usr/bin/env bash
    set -euo pipefail
    architecture=$1
    rpm_checksum=$2
    rpm_path=$3
    rpm_directory="https://downloads.1password.com/linux/rpm/stable/${architecture}"

    curl --fail --silent --show-error --location --retry 3 \
        --output "${rpm_path}" "${rpm_directory}/${rpm_file//ARCH/${architecture}}"
    printf '%s  %s\n' "${rpm_checksum}" "${rpm_path}" | sha256sum --check

[private]
stage-rpm rpm rootfs:
    #!/usr/bin/env bash
    set -euo pipefail
    rpm_path=$1
    rootfs=$2

    # Extract only the payload. The package recipe handles required scriptlets.
    (
        cd "${rootfs}"
        rpm2cpio "${rpm_path}" | cpio -id --quiet --no-absolute-filenames
    )
    cp -R usr "${rootfs}/"

[private]
check-tree rootfs base paths:
    #!/usr/bin/env bash
    set -euo pipefail
    rootfs=$1
    reference_root=$2
    paths_file=$3

    unexpected_path="$(find "${rootfs}" -mindepth 1 -maxdepth 1 ! -name usr -print -quit)"
    if [[ -n "${unexpected_path}" || -e "${rootfs}/usr/sbin" ]]; then
        printf 'Unexpected path in sysext staging tree: %s\n' \
            "${unexpected_path:-/usr/sbin}" >&2
        exit 1
    fi

    find "${rootfs}/usr" -mindepth 1 -print0 > "${paths_file}"
    while IFS= read -r -d '' staged_path; do
        relative_path="${staged_path#"${rootfs}/"}"
        reference_path="${reference_root}/${relative_path}"

        # A dangling symlink still occupies a path in the reference image.
        if [[ ! -e "${reference_path}" && ! -L "${reference_path}" ]]; then
            continue
        fi

        # Both trees can share directories, but neither can replace a file
        # or symlink from the reference image.
        if [[ -d "${reference_path}" && ! -L "${reference_path}" &&
              -d "${staged_path}" && ! -L "${staged_path}" ]]; then
            continue
        fi

        printf 'Extension would shadow /%s in %s\n' \
            "${relative_path}" "${target_image}" >&2
        exit 1
    done < "${paths_file}"

[private]
build-erofs rootfs base image:
    #!/usr/bin/env bash
    set -euo pipefail

    rootfs=$1
    reference_root=$2
    image=$3
    file_contexts="${reference_root}/${contexts_dir}/file_contexts"

    if [[ ! -r "${file_contexts}" ]]; then
        printf 'SELinux file contexts missing in %s\n' "$target_image" >&2
        exit 1
    fi

    # Apply the reference policy without relabeling the staging directory.
    mkfs.erofs --quiet -zlz4 -T0 -U clear \
        --file-contexts="${file_contexts}" "${image}" "${rootfs}"

# Verify package permissions and release metadata in an existing raw image.
verify image:
    #!/usr/bin/env bash
    set -euo pipefail

    image=$1
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT

    # Check the packaged files so the build catches metadata lost by mkfs.
    fsck.erofs --extract="$work" --preserve "${image}"
    just check-package "$work"

    metadata="${work}/usr/lib/extension-release.d/extension-release.${name}"
    image_filename=${image##*/}
    if [[ ! "${image_filename}" =~ -([0-9]+)-(x86-64|arm64)\.raw$ ]]; then
        printf 'Unexpected image filename: %s\n' "${image_filename}" >&2
        exit 1
    fi

    grep -Fxq 'ID=_any' "${metadata}"
    grep -Fxq "VERSION_ID=${BASH_REMATCH[1]}" "$metadata"
    grep -Fxq "ARCHITECTURE=${BASH_REMATCH[2]}" "$metadata"

[private]
check-file file expected:
    #!/usr/bin/env bash
    set -euo pipefail

    file=$1
    expected=$2
    if [[ ! -f "${file}" || -L "${file}" ]]; then
        printf 'Missing regular file: %s\n' "${file}" >&2
        exit 1
    fi

    actual="$(stat -c '%u:%g:%a' -- "${file}")"
    if [[ "${actual}" != "${expected}" ]]; then
        printf '%s: expected %s, got %s\n' "${file}" "${expected}" "${actual}" >&2
        exit 1
    fi

[private]
check-link file target:
    #!/usr/bin/env bash
    file=$1
    target=$2

    if [[ ! -L "${file}" || "$(readlink -- "${file}")" != "${target}" ]]; then
        printf '%s: expected a symlink to %s\n' "${file}" "${target}" >&2
        exit 1
    fi

# Render the transfer definition consumed by updex catalog.
catalog:
    #!/usr/bin/env bash
    cat <<EOF
    [Transfer]
    Verify=false

    [Source]
    Type=url-file
    Path=https://github.com/bsherman/bos-sysexts/releases/download/$name/
    MatchPattern=$name-@v-%w-%a.raw

    [Target]
    Type=regular-file
    Path=/var/lib/extensions.d/
    MatchPattern=$name-@v-%w-%a.raw
    EOF
