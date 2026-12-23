# SPDX-FileCopyrightText: Timothée Ravier <tim@siosm.fr>
# SPDX-License-Identifier: Apache-2.0 AND MIT
# Shared build steps, imported by each extension's Justfile.
# The RPM extraction and EROFS packaging approach came from
# fedora-sysexts/community's sysext.just (MIT). This file is maintained here
# and does not track the upstream file.

set positional-arguments
set allow-duplicate-recipes

export LC_ALL := "C"
export output_dir := justfile_directory() / "../dist"
export contexts_dir := "etc/selinux/targeted/contexts/files"
ucore_reference := env("UCORE_REFERENCE_IMAGE", "ghcr.io/bsherman/bos:ucore-nano")

# Build and verify an image for the selected architecture.
build arch=`uname -m`:
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    image_version="$(just image-version)"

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
    mkdir "${rootfs}"

    # Mount the reference image without running binaries from it.
    reference_image_id="$(just pull-reference "${architecture}")"
    container="$(podman create "${reference_image_id}" true)"
    reference_root="$(podman mount "${container}")"
    target_info="$(just target-info "${architecture}" "${reference_root}")"
    read -r fedora_version image_arch <<< "${target_info}"
    if [[ -n ${components:-} ]]; then
        just stage-components "$architecture" "$fedora_version" "$reference_root" "$work"
    fi
    just stage-packages "${architecture}" "${fedora_version}" \
        "${rootfs}" "${reference_root}" "${work}"
    just install-package "${rootfs}"

    # systemd-sysext uses these fields to decide whether to merge the image.
    metadata_dir="${rootfs}/usr/lib/extension-release.d"
    install -d "${metadata_dir}"
    metadata="${metadata_dir}/extension-release.${name}"
    printf '%s\n' "ID=${release_id:-_any}" > "$metadata"
    if [[ ${require_ucore_level:-no} == yes ]]; then
        level="ucore-${fedora_version}"
        if ! grep -Fxq "SYSEXT_LEVEL=$level" "$reference_root/usr/lib/os-release"; then
            printf 'Reference image %s must declare SYSEXT_LEVEL=%s\n' "$target_image" "$level" >&2
            exit 1
        fi
        printf 'SYSEXT_LEVEL=%s\n' "$level" >> "$metadata"
    else
        printf 'VERSION_ID=%s\n' "$fedora_version" >> "$metadata"
    fi
    printf 'ARCHITECTURE=%s\n' "$image_arch" >> "$metadata"
    if [[ -d "${rootfs}/usr/lib/systemd/system" ]]; then
        printf '%s\n' 'EXTENSION_RELOAD_MANAGER=1' >> "${metadata_dir}/extension-release.${name}"
    fi
    just check-tree "${rootfs}" "${reference_root}" "${work}/paths"

    image="${work}/${name}-${image_version}-${fedora_version}-${image_arch}.raw"
    just build-erofs "${rootfs}" "${reference_root}" "${image}"
    just verify "${image}"
    if [[ "${architecture}" == "$(uname -m)" ]]; then
        just check-runtime "${rootfs}" "${reference_root}"
    else
        printf 'Skipping runtime checks for non-native architecture %s\n' "${architecture}" >&2
    fi

    mkdir -p "$output_dir"
    output="$output_dir/${image##*/}"
    # Expose the image only after it has been verified and copied.
    staged_image=$(mktemp "$output_dir/.image.XXXXXXXX")
    install -m0644 "$image" "$staged_image"
    mv -f -- "$staged_image" "$output"
    printf '%s\n' "$output"

[private]
image-version:
    #!/usr/bin/env bash
    set -euo pipefail

    # Keep the release numeric, with the optional Fedora RPM dist tag.
    # A numeric packaging suffix sorts after the original RPM release in updex.
    version_pattern='^[0-9]+(\.[0-9]+)+-[1-9][0-9]*(\.fc[0-9]+)?$'
    if [[ ${bundle:-} == yes ]]; then
        version_pattern='^[0-9]{4}\.(0[1-9]|1[0-2])\.(0[1-9]|[12][0-9]|3[01])-[1-9][0-9]*$'
        if [[ -n ${revision:-} ]]; then
            printf 'Bump the dated release number for %s instead of setting revision\n' "$name" >&2
            exit 1
        fi
    fi
    if [[ ! "$version" =~ $version_pattern ||
          ( -n ${revision:-} && ! "$revision" =~ ^[1-9][0-9]*$ ) ]]; then
        printf 'Unsupported version or revision for %s: %s %s\n' \
            "$name" "$version" "${revision:-}" >&2
        exit 1
    fi
    printf '%s%s\n' "$version" "${revision:+.$revision}"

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

[private]
stage-components arch fedora_version base work:
    #!/usr/bin/env bash
    set -euo pipefail

    repo=$(dirname "$PWD")
    just --justfile "$repo/Justfile" deployments >/dev/null
    for component in ${components:-}; do
        recipe="$repo/$component/Justfile"
        work="$4/components/$component"
        rootfs="$work/rootfs"
        mkdir -p "$rootfs"
        env -u bundle -u revision -u rpm_name \
            just --justfile "$recipe" stage-packages "$1" "$2" "$rootfs" "$3" "$work"
        just --justfile "$recipe" install-package "$rootfs"
        just --justfile "$recipe" check-package "$rootfs"
        env -u replaces_rpm just --justfile "$recipe" check-tree "$rootfs" "$3" "$work/paths"
        # The disposable reference is now the base plus this component.
        cp -a "$rootfs/usr/." "$3/usr/"
    done

[private]
stage-packages arch fedora_version rootfs base work:
    #!/usr/bin/env bash
    set -euo pipefail
    architecture=$1
    fedora_version=$2
    rootfs=$3
    reference_root=$4
    work=$5
    lock="packages.${architecture}.lock"

    if [[ ! -f "$lock" ]]; then
        printf '%s does not support %s: missing %s\n' "$name" "$architecture" "$lock" >&2
        exit 1
    fi
    just download-locked-rpms "$lock" "$fedora_version" "${work}/rpms"
    shopt -s nullglob
    just stage-locked-rpms "$architecture" "$rootfs" "$reference_root" \
        "$work/rpms" "$work"/components/*/rpms/*.rpm

    if [[ -d usr ]]; then
        cp -R usr "${rootfs}/"
    fi

[private]
download-locked-rpms lock fedora_version destination:
    #!/usr/bin/env bash
    set -euo pipefail
    lock=$1
    fedora_version=$2
    destination=$3

    read -r header < "$lock"
    if [[ "$header" != "# Fedora $fedora_version" && "$header" != "# Fedora any" ]]; then
        printf '%s does not match Fedora %s\n' "$lock" "$fedora_version" >&2
        exit 1
    fi

    mkdir "$destination"
    while read -r checksum url || [[ -n "$checksum$url" ]]; do
        filename=${url##*/}
        if [[ ! "$checksum" =~ ^[a-f0-9]{64}$ ||
              "$url" != https://*/* ||
              ! "$filename" =~ ^[A-Za-z0-9._+~-]+\.rpm$ ]]; then
            printf 'Invalid RPM lock entry in %s: %s %s\n' "$lock" "$checksum" "$url" >&2
            exit 1
        fi
        if [[ -e "$destination/$filename" ]]; then
            printf 'Duplicate RPM filename in %s: %s\n' "$lock" "$filename" >&2
            exit 1
        fi
        just download-rpm "$url" "$checksum" "$destination/$filename"
    done < <(tail -n +2 "$lock")

[private]
stage-locked-rpms arch rootfs base rpm_dir *component_rpms:
    #!/usr/bin/env bash
    set -euo pipefail
    architecture=$1
    rootfs=$2
    reference_root=$3
    shopt -s nullglob
    rpms=("$4"/*.rpm)
    shift 4

    if (( ${#rpms[@]} == 0 )); then
        printf '%s has no RPMs in its lock\n' "$name" >&2
        exit 1
    fi
    if [[ ${bundle:-} != yes ]]; then
        if (( ${#rpms[@]} != 1 )); then
            printf '%s must lock exactly one RPM\n' "$name" >&2
            exit 1
        fi
        just check-rpm-version "${rpms[0]}"
    fi
    just check-rpm-transaction "$reference_root" "$@" "${rpms[@]}"
    for rpm_path in "${rpms[@]}"; do
        just check-rpm-payload "$rpm_path" "$architecture"
        just stage-rpm "$rpm_path" "$rootfs"
    done

    # Use direct links so both developer images agree without /etc/alternatives.
    if [[ -x "$rootfs/usr/bin/ld.bfd" ]]; then
        ln -sfn ld.bfd "$rootfs/usr/bin/ld"
    fi
    if [[ -x "$rootfs/usr/bin/soelim.groff" ]]; then
        ln -sfn soelim.groff "$rootfs/usr/bin/soelim"
    fi

[private]
check-rpm-version rpm:
    #!/usr/bin/env bash
    set -euo pipefail
    expected="${rpm_name:-$name} 0 $version"
    actual=$(rpm -qp --nosignature --qf '%{NAME} %{EPOCHNUM} %{VERSION}-%{RELEASE}' "$1")
    if [[ "$actual" != "$expected" ]]; then
        printf 'Unexpected RPM metadata: expected %s, got %s\n' "$expected" "$actual" >&2
        exit 1
    fi

# Check dependencies together without changing the reference or running scriptlets.
[private]
check-rpm-transaction base +rpms:
    #!/usr/bin/env bash
    set -euo pipefail
    reference_root=$1
    shift
    rpm --root "$reference_root" --dbpath /usr/share/rpm \
        -U --test --noscripts --notriggers --replacepkgs --nosignature --ignorearch "$@"

[private]
check-rpm-payload rpm architecture:
    #!/usr/bin/env bash
    set -euo pipefail
    rpm_path=$1
    architecture=$2

    rpm_arch="$(rpm -qp --nosignature --qf '%{ARCH}' "$rpm_path")"
    if [[ "$rpm_arch" != "$architecture" && "$rpm_arch" != noarch ]]; then
        printf 'Unexpected RPM architecture %s: %s\n' "$rpm_arch" "$rpm_path" >&2
        exit 1
    fi

    # cpio cannot restore file capabilities or named ownership. Check paths
    # that may be shipped, including /lib or /opt files relocated under /usr.
    rpm -qp --nosignature \
        --qf '[%{FILENAMES}\t%{FILEUSERNAME}\t%{FILEGROUPNAME}\t%{FILECAPS}\n]' "$rpm_path" |
        while IFS=$'\t' read -r path owner group capabilities; do
            case "$path" in
                /usr/* | /bin/* | /sbin/* | /lib/* | /lib64/* | /opt/*) ;;
                *) continue ;;
            esac
            if [[ "$owner" != root || "$group" != root ||
                  ( -n "$capabilities" && "$capabilities" != "(none)" ) ]]; then
                printf 'Unsupported RPM file metadata: %s %s:%s %s\n' \
                    "$path" "$owner" "$group" "$capabilities" >&2
                exit 1
            fi
        done

[private]
download-rpm url checksum output:
    #!/usr/bin/env bash
    set -euo pipefail
    curl --fail --silent --show-error --location --retry 3 --output "$3" "$1"
    printf '%s  %s\n' "$2" "$3" | sha256sum --check --quiet

[private]
stage-rpm rpm rootfs:
    #!/usr/bin/env bash
    set -euo pipefail
    cd "$2"
    # Extract only the payload. The package recipe handles required scriptlets.
    rpm2cpio "$1" | cpio -idu --quiet --no-absolute-filenames

[private]
check-runtime rootfs base:
    @true

# Test programs with the reference image's interpreter, libraries and files.
# The reference root is a disposable Podman container, not the build host.
[private]
run-with-reference rootfs base script *args:
    #!/usr/bin/env bash
    set -euo pipefail
    cp -a "$1/usr/." "$2/usr/"
    reference_root=$2
    script=$3
    shift 3
    # Valgrind needs procfs, and Ninja opens /dev/null when spawning commands.
    # Keep both mounts scoped to the smoke check.
    # shellcheck disable=SC2016
    unshare --mount --propagation private bash -euc '
        reference_root=$1
        script=$2
        shift 2
        mount --rbind /proc "$reference_root/proc"
        touch "$reference_root/dev/null"
        mount --bind /dev/null "$reference_root/dev/null"
        env -i PATH=/usr/bin:/usr/sbin HOME=/root LC_ALL=C \
            chroot "$reference_root" /usr/bin/bash -euc "$script" -- "$@"
    ' -- "$reference_root" "$script" "$@"

[private]
check-tree rootfs base paths:
    #!/usr/bin/env bash
    set -euo pipefail
    rootfs=$1
    reference_root=$2
    paths_file=$3
    allowed_paths="${paths_file}.allowed"
    : > "$allowed_paths"
    if [[ -n ${replaces_rpm:-} ]] &&
        rpm --dbpath "${reference_root}/usr/share/rpm" -q "${replaces_rpm}" >/dev/null; then
        rpm --dbpath "${reference_root}/usr/share/rpm" -ql "${replaces_rpm}" |
            sed -e 's|^/lib/|/usr/lib/|' -e 's|^/usr/sbin/|/usr/bin/|' > "$allowed_paths"
    fi

    unexpected_path="$(find "${rootfs}" -mindepth 1 -maxdepth 1 ! -name usr -print -quit)"
    if [[ -n "${unexpected_path}" || -e "${rootfs}/usr/sbin" || -L "${rootfs}/usr/sbin" ]]; then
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

        if [[ ! -d "${staged_path}" && ! -d "${reference_path}" ]] &&
            grep -Fxq "/${relative_path}" "$allowed_paths"; then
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

    grep -Fxq "ID=${release_id:-_any}" "${metadata}"
    fedora_version=${BASH_REMATCH[1]}
    grep -Fxq "ARCHITECTURE=${BASH_REMATCH[2]}" "$metadata"
    if [[ ${require_ucore_level:-no} == yes ]]; then
        grep -Fxq "SYSEXT_LEVEL=ucore-$fedora_version" "$metadata"
        if grep -q '^VERSION_ID=' "$metadata"; then
            printf 'VERSION_ID would allow hosts without the required SYSEXT_LEVEL\n' >&2
            exit 1
        fi
    else
        grep -Fxq "VERSION_ID=$fedora_version" "$metadata"
    fi
    if [[ -d "${work}/usr/lib/systemd/system" ]]; then
        grep -Fxq 'EXTENSION_RELOAD_MANAGER=1' "$metadata"
    fi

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
    @just transfer

[private]
deployment:
    #!/usr/bin/env bash
    set -euo pipefail

    case "$deploy_target" in
        ucore-nano | bazzite) ;;
        *) printf 'Invalid deploy target for %s: %s\n' "$name" "$deploy_target" >&2; exit 1 ;;
    esac
    if [[ ${require_ucore_level:-no} == yes &&
          ( "$deploy_target" != ucore-nano || ${release_id:-_any} != fedora ) ]]; then
        printf '%s needs a Fedora ID and a nano deploy target to require the uCore level\n' "$name" >&2
        exit 1
    fi
    jq -nc --arg name "$name" --arg target "$deploy_target" --arg components "${components:-}" \
        --arg component_only "${component_only:-no}" \
        '{name: $name, target: $target, component_only: ($component_only == "yes"),
          components: ($components | [splits("[[:space:]]+") | select(length > 0)] | unique)}'

[private]
transfer features="":
    #!/usr/bin/env bash
    set -euo pipefail

    printf '[Transfer]\n'
    if [[ -n $1 ]]; then
        printf 'Features=%s\n' "$1"
    fi
    cat <<EOF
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
