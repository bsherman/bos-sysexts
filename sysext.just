# SPDX-FileCopyrightText: Timothée Ravier <tim@siosm.fr>
# SPDX-License-Identifier: Apache-2.0 AND MIT
# Shared build steps, imported by each extension's Justfile.
# The RPM extraction and EROFS packaging approach came from
# fedora-sysexts/community's sysext.just (MIT). This file is maintained here
# and does not track the upstream file.

set positional-arguments
set allow-duplicate-recipes

export LC_ALL := "C"
export name := file_name(justfile_directory())
export output_dir := justfile_directory() / "../dist"
export contexts_dir := "etc/selinux/targeted/contexts/files"
export ucore_reference := env("UCORE_REFERENCE_IMAGE", "ghcr.io/bsherman/bos:ucore-nano")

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
    for extension in ${required_sysexts:-}; do
        # Images with their own Perl are used without the perl extension.
        if [[ ${larger_image:-no} == yes && $extension == perl ]] &&
            rpm --dbpath "$reference_root/usr/share/rpm" -q perl-libs >/dev/null; then
            continue
        fi
        just add-required-sysext "$extension" "$architecture" "$fedora_version" \
            "$reference_root" "$work"
    done
    just stage-packages "${architecture}" "${fedora_version}" \
        "${rootfs}" "${reference_root}" "${work}"
    just install-package "${rootfs}"

    # systemd-sysext uses these fields to decide whether to merge the image.
    metadata_dir="${rootfs}/usr/lib/extension-release.d"
    install -d "${metadata_dir}"
    metadata="${metadata_dir}/extension-release.${name}"
    if [[ ${require_ucore_level:-no} == yes ]]; then
        level="ucore-$fedora_version"
        if ! grep -Fxq "SYSEXT_LEVEL=$level" "$reference_root/usr/lib/os-release"; then
            printf '%s must declare SYSEXT_LEVEL=%s\n' "$target_image" "$level" >&2
            exit 1
        fi
        printf '%s\n' 'ID=fedora' "SYSEXT_LEVEL=$level" "ARCHITECTURE=$image_arch" > "$metadata"
    else
        printf '%s\n' "ID=${release_id:-_any}" \
            "VERSION_ID=$fedora_version" "ARCHITECTURE=$image_arch" > "$metadata"
    fi
    if [[ -d "${rootfs}/usr/lib/systemd/system" ]]; then
        printf '%s\n' 'EXTENSION_RELOAD_MANAGER=1' >> "$metadata"
    fi
    just check-tree "${rootfs}" "${reference_root}" "${work}/paths"
    if [[ -n ${transaction_only_packages:-} ]]; then
        just check-libraries "${rootfs}" "${reference_root}"
    fi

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

# Check that the extension also fits the larger uCore images it supports. This
# builds it against each one and throws the result away.
check-images arch=`uname -m` *images:
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    shift
    if [[ ${supports_larger_images:-no} != yes ]]; then
        printf '%s is not checked against the larger uCore images\n' "$name" >&2
        exit 0
    fi
    images=("$@")
    if (( ${#images[@]} == 0 )); then
        images=(ghcr.io/bsherman/bos:ucore-minimal ghcr.io/bsherman/bos:ucore)
        # bOS publishes ucore-hci for x86_64 only.
        if [[ $architecture == x86_64 ]]; then
            images+=(ghcr.io/bsherman/bos:ucore-hci)
        fi
    fi

    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    export larger_image=yes
    export rpm_cache=${rpm_cache:-$work/rpms}
    failed=()
    for image in "${images[@]}"; do
        printf 'Checking %s against %s\n' "$name" "$image" >&2
        if UCORE_REFERENCE_IMAGE=$image just output_dir="$work/dist" build "$architecture"; then
            printf '%s fits %s\n' "$name" "$image" >&2
        else
            failed+=("$image")
        fi
    done
    if (( ${#failed[@]} > 0 )); then
        printf '%s does not pass against: %s\n' "$name" "${failed[*]}" >&2
        exit 1
    fi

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

# Lock the extension's fedora_packages without upgrading the base.
lock-rpms arch:
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    if [[ -z ${fedora_packages:-} ]]; then
        printf '%s has no fedora_packages to lock\n' "$name" >&2
        exit 1
    fi
    if [[ $EUID != 0 ]]; then
        printf 'Run with sudo or podman unshare\n' >&2
        exit 1
    fi
    if [[ $target_image != "$ucore_reference" ]]; then
        printf 'RPM lock resolution is only supported for nano extensions\n' >&2
        exit 1
    fi

    lock="packages.$architecture.lock"
    work=$(mktemp -d --tmpdir="$PWD" ".$lock.XXXXXXXX")
    cleanup() {
        if [[ -n ${container:-} ]]; then
            podman rm --force "$container" >/dev/null || true
        fi
        rm -rf -- "$work"
    }
    trap cleanup EXIT

    reference_image_id=$(just pull-reference "$architecture")
    container=$(podman create "$reference_image_id" true)
    reference_root=$(podman mount "$container")
    target_info=$(just target-info "$architecture" "$reference_root")
    read -r fedora_version _ <<< "$target_info"
    key="$reference_root/usr/share/pki/rpm-gpg/RPM-GPG-KEY-fedora-$fedora_version-primary"
    rpm --dbpath "$work/keyring" --import "$key"

    # Leave out packages that a required sysext already provides.
    for extension in ${required_sysexts:-}; do
        just add-required-sysext "$extension" "$architecture" "$fedora_version" \
            "$reference_root" "$work"
    done

    just resolve-rpms "$architecture" "$fedora_version" "$reference_root" "$work"
    just write-rpm-lock "$architecture" "$fedora_version" "$work" "$lock"

# Download the RPMs that DNF would add to nano, and list their URLs.
[private]
resolve-rpms arch fedora_version base work:
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    fedora_version=$2
    reference_root=$3
    work=$4
    # fedora_packages_<arch> lists packages that only one architecture needs.
    arch_packages="fedora_packages_$architecture"
    read -ra requested_packages <<< "${fedora_packages:?} ${!arch_packages:-}"

    # Resolve against a copy of nano's RPM database.
    install_root="$work/root"
    mkdir -p "$install_root/usr/share"
    cp -a "$reference_root/usr/share/rpm" "$install_root/usr/share/"
    base_packages=$(rpm --dbpath "$install_root/usr/share/rpm" -qa --qf '%{NAME}\n' | sort -u | paste -sd,)
    if [[ -z $base_packages ]]; then
        printf 'The nano reference RPM database is empty\n' >&2
        exit 1
    fi

    fedora_repo="fedora,https://dl.fedoraproject.org/pub/fedora/linux/releases/$fedora_version/Everything/$architecture/os/"
    archive_repo="updates-archive,https://fedoraproject-updates-archive.fedoraproject.org/fedora/$fedora_version/$architecture/"
    dnf_options=(
        --installroot="$install_root"
        --releasever="$fedora_version"
        --forcearch="$architecture"
        --setopt=reposdir=/dev/null
    )
    # Never replace a package that nano already has.
    install_options=(
        --repofrompath="$fedora_repo"
        --repofrompath="$archive_repo"
        --setopt=updates-archive.cost=10000
        --setopt=install_weak_deps=False
        --setopt="fedora.excludepkgs=$base_packages"
        --setopt="updates-archive.excludepkgs=$base_packages"
    )
    dnf5 -y "${dnf_options[@]}" "${install_options[@]}" install --no-best \
        --store="$work/transaction" "${requested_packages[@]}"

    transaction="$work/transaction/transaction.json"
    if ! jq -e '.rpms | length > 0' "$transaction" >/dev/null; then
        printf 'Nothing to lock: DNF selected no packages\n' >&2
        exit 1
    fi
    if ! jq -e '.rpms | all(.action == "Install")' "$transaction" >/dev/null; then
        printf 'Cannot lock: DNF would touch a package from nano or a required sysext\n' >&2
        exit 1
    fi

    # Look up each URL only in the repository that DNF took the RPM from.
    for repo in "$fedora_repo" "$archive_repo"; do
        mapfile -t packages < <(jq -r --arg repo "@stored_transaction(${repo%%,*})" \
            '.rpms[] | select(.repo_id == $repo) | .nevra' "$transaction")
        if (( ${#packages[@]} > 0 )); then
            dnf5 -q "${dnf_options[@]}" --repofrompath="$repo" repoquery --available \
                --queryformat '%{location}\n' "${packages[@]}"
        fi
    done > "$work/urls"

# Check the downloaded RPMs and replace the lock only if they all pass.
[private]
write-rpm-lock arch fedora_version work lock:
    #!/usr/bin/env bash
    set -euo pipefail

    architecture=$1
    fedora_version=$2
    work=$3
    lock=$4

    for rpm_path in "$work"/transaction/packages/*.rpm; do
        filename=${rpm_path##*/}
        if [[ $filename != *."$architecture".rpm && $filename != *.noarch.rpm ]]; then
            printf 'Unexpected RPM architecture: %s\n' "$filename" >&2
            exit 1
        fi
        rpmkeys --dbpath "$work/keyring" --define '_pkgverify_level all' --checksig "$rpm_path" >&2

        mapfile -t urls < <(grep -F "/$filename" "$work/urls")
        if (( ${#urls[@]} != 1 )) || [[ ${urls[0]} != https://* ]]; then
            printf 'Expected one HTTPS URL for %s, found %s\n' "$filename" "${#urls[@]}" >&2
            exit 1
        fi
        checksum=$(sha256sum "$rpm_path")
        printf '%s %s\n' "${checksum%% *}" "${urls[0]}"
    done > "$work/entries"

    printf '# Fedora %s\n' "$fedora_version" > "$work/$lock"
    sort -k2,2 "$work/entries" >> "$work/$lock"
    chmod 0644 "$work/$lock"
    mv -f -- "$work/$lock" "$lock"

# Add another sysext to the disposable reference, as it would be on the host.
# The build then fails if this extension ships any of the same files.
[private]
add-required-sysext extension arch fedora_version base work:
    #!/usr/bin/env bash
    set -euo pipefail
    recipe_file="../$1/Justfile"
    architecture=$2
    fedora_version=$3
    reference_root=$4
    work="$5/$1"
    rootfs="$work/rootfs"

    mkdir -p "$rootfs"
    just --justfile "$recipe_file" stage-packages "$architecture" "$fedora_version" \
        "$rootfs" "$reference_root" "$work"
    just --justfile "$recipe_file" install-package "$rootfs"
    just check-tree "$rootfs" "$reference_root" "$work/paths"
    cp -a "$rootfs/usr/." "$reference_root/usr/"

    # Record the RPMs so this extension's dependency check can find them.
    rpm --root "$reference_root" --dbpath /usr/share/rpm \
        -U --justdb --noscripts --notriggers --replacepkgs --nosignature --ignorearch "$work"/rpms/*.rpm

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
    just stage-locked-rpms "$architecture" "$rootfs" "$reference_root" "${work}/rpms"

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
        architecture=${lock#packages.}
        just suggest-lock "${architecture%.lock}"
        exit 1
    fi

    mkdir "$destination"
    while read -r checksum url || [[ -n "$checksum$url" ]]; do
        filename=${url##*/}
        if [[ ! "$checksum" =~ ^[a-f0-9]{64}$ ||
              "$url" != https://*/* ||
              ! "$filename" =~ ^[A-Za-z0-9._+~^-]+\.rpm$ ]]; then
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
stage-locked-rpms arch rootfs base rpm_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    architecture=$1
    rootfs=$2
    reference_root=$3
    rpm_dir=$4
    payload_rpms=()
    transaction_rpms=()
    for rpm_path in "$rpm_dir"/*.rpm; do
        just check-rpm-payload "$rpm_path" "$architecture"
        transaction_rpms+=("$rpm_path")
        package=$(rpm -qp --nosignature --qf '%{NAME}' "$rpm_path")
        if [[ " ${transaction_only_packages:-} " == *" $package "* ]]; then
            continue
        fi
        payload_rpms+=("$rpm_path")
    done

    if [[ ${bundle:-} != yes ]]; then
        if (( ${#payload_rpms[@]} != 1 )); then
            printf '%s must ship exactly one RPM\n' "$name" >&2
            exit 1
        fi
        just check-rpm-version "${payload_rpms[0]}"
    fi
    if ! just check-rpm-transaction "$reference_root" "${transaction_rpms[@]}"; then
        just suggest-lock "$architecture"
        exit 1
    fi
    for rpm_path in "${payload_rpms[@]}"; do
        just stage-rpm "$rpm_path" "$rootfs"
    done
    for path in ${unshipped_files:-}; do
        rm -- "$rootfs$path"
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
    expected="${rpm_name:-$name} ${rpm_epoch:-0} $version"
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
    base_rpm=(rpm --root "$reference_root" --dbpath /usr/share/rpm)
    status=0

    # The image may already have some of these packages. RPM would accept a newer
    # one here, but on the host the extension's files would hide the image's.
    if [[ ${supports_larger_images:-no} == yes ]]; then
        for rpm_path in "$@"; do
            read -r package locked < <(rpm -qp --nosignature --qf '%{NAME} %{EVR}\n' "$rpm_path")
            if installed=$("${base_rpm[@]}" -q --qf '%{EVR}' "$package") &&
                [[ $installed != "$locked" ]]; then
                printf '%s: %s ships %s, but %s has %s\n' \
                    "$package" "$name" "$locked" "$target_image" "$installed" >&2
                status=1
            fi
        done
    fi

    errors=$("${base_rpm[@]}" -U --test --noscripts --notriggers --replacepkgs \
        --nosignature --ignorearch "$@" 2>&1) || status=1
    if [[ -n $errors ]]; then
        printf '%s\n' "$errors" >&2
    fi

    # RPM names the version it needs, but not the one in the image.
    needed='^[[:space:]]*([^ (]+)(\([a-z0-9]+-64\))? ([<>=]+ [^ ]+) is needed by (.+)$'
    while IFS= read -r line; do
        if [[ $line =~ $needed ]] &&
            installed=$("${base_rpm[@]}" -q --qf '%{EVR}' "${BASH_REMATCH[1]}"); then
            printf '%s: %s needs %s, but %s has %s\n' "${BASH_REMATCH[1]}" \
                "${BASH_REMATCH[4]}" "${BASH_REMATCH[3]}" "$target_image" "$installed" >&2
        fi
    done <<< "$errors"
    exit "$status"

[private]
suggest-lock arch:
    #!/usr/bin/env bash
    if [[ -n ${fedora_packages:-} ]]; then
        printf 'To update the lock, run: podman unshare just lock-rpms %s %s\n' "$name" "$1" >&2
        printf 'If the lock does not change, this image has to be rebuilt: %s\n' "$target_image" >&2
    fi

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
            if [[ " ${unshipped_files:-} " == *" $path "* ]]; then
                continue
            fi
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
    cached=${rpm_cache:+$rpm_cache/$2}
    if [[ -n $cached && -f $cached ]]; then
        cp -- "$cached" "$3"
    else
        # Fedora's updates archive returns 404 for names like gcc-c++ unless + is encoded.
        curl --fail --silent --show-error --location --retry 3 --output "$3" "${1//+/%2B}"
    fi
    printf '%s  %s\n' "$2" "$3" | sha256sum --check --quiet
    if [[ -n $cached && ! -f $cached ]]; then
        install -D -m0644 -- "$3" "$cached"
    fi

[private]
stage-rpm rpm rootfs:
    #!/usr/bin/env bash
    set -euo pipefail
    cd "$2"
    # Extract only the payload. The package recipe handles required scriptlets.
    # cpio can stop before the last padding. Read it all, or SIGPIPE fails the build.
    rpm2cpio "$1" | { cpio -idu --quiet --no-absolute-filenames && cat >/dev/null; }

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

        # The larger images may already have the same file or symlink. Its owner
        # and mode must match too, because the extension's would replace them.
        if [[ ${larger_image:-no} == yes && ! -d "${staged_path}" &&
              "$(stat -c '%u:%g:%a' -- "${staged_path}")" == "$(stat -c '%u:%g:%a' -- "${reference_path}")" ]] &&
            diff -q --no-dereference "${staged_path}" "${reference_path}" >/dev/null; then
            continue
        fi

        printf 'Extension would shadow /%s in %s\n' \
            "${relative_path}" "${target_image}" >&2
        exit 1
    done < "${paths_file}"

# RPM's check does not notice a library that is missing because its RPM is left
# out. Read the files instead of running them, so this covers every architecture.
[private]
check-libraries rootfs base:
    #!/usr/bin/env bash
    set -euo pipefail
    rootfs=$1
    reference_root=$2
    if ! command -v readelf >/dev/null; then
        printf 'Install binutils: the library check needs readelf\n' >&2
        exit 1
    fi
    checked=0
    status=0
    while IFS= read -r -d '' file; do
        # Skip scripts and other files that are not ELF.
        dynamic=$(readelf --wide --dynamic "$file" 2>/dev/null) || continue
        checked=$((checked + 1))
        # The loader also looks in directories named by the file itself.
        path=${file#"$rootfs"}
        directories=$(sed -nE 's/.*\((RPATH|RUNPATH)\).*\[(.*)\]$/\2/p' <<< "$dynamic")
        # shellcheck disable=SC2016
        directories=${directories//'$ORIGIN'/${path%/*}}
        while read -r library; do
            # The program loader is not in the library directory.
            [[ $library != ld-linux-* ]] || continue
            while read -r directory; do
                if [[ -e "$rootfs$directory/$library" || -e "$reference_root$directory/$library" ]]; then
                    continue 2
                fi
            done < <(tr ':' '\n' <<< "${directories:+$directories:}/usr/lib64")
            printf '%s needs %s, which neither the extension nor %s has\n' \
                "$path" "$library" "$target_image" >&2
            status=1
        done < <(sed -nE 's/.*\(NEEDED\).*\[(.*)\]$/\1/p' <<< "$dynamic")
    done < <(find "$rootfs/usr" -type f \( -perm /111 -o -name '*.so*' \) -print0)
    printf 'Checked the libraries of %s files\n' "$checked" >&2
    exit "$status"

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

    timestamp=0
    if [[ ${dated_files:-} == yes ]]; then
        # Turn a bundle version such as 2026.12.28-1 into a time.
        day=$(date --utc --date="$(tr . - <<< "${version%-*}")" +%s)
        timestamp=$((day + ${version##*-}))
    fi

    # Apply the reference policy without relabeling the staging directory.
    mkfs.erofs --quiet -zlz4 -T"$timestamp" -U clear \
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

    fedora_version=${BASH_REMATCH[1]}
    image_arch=${BASH_REMATCH[2]}
    if [[ ${require_ucore_level:-no} == yes ]]; then
        grep -Fxq 'ID=fedora' "$metadata"
        grep -Fxq "SYSEXT_LEVEL=ucore-$fedora_version" "$metadata"
        if grep -q '^VERSION_ID=' "$metadata"; then
            printf 'VERSION_ID must be absent when the image requires a sysext level\n' >&2
            exit 1
        fi
    else
        grep -Fxq "ID=${release_id:-_any}" "$metadata"
        grep -Fxq "VERSION_ID=$fedora_version" "$metadata"
    fi
    grep -Fxq "ARCHITECTURE=$image_arch" "$metadata"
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
