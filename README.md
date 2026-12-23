# bos-sysexts

System extensions for [bOS](https://github.com/bsherman/bos), packaged from
pinned upstream RPMs as EROFS `.raw` images.

| Extension | bOS hosts | Build reference | Architectures |
| --- | --- | --- | --- |
| `1password-cli` | uCore and Bazzite | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `1password-gui` | Bazzite | `ghcr.io/ublue-os/bazzite:stable` | x86_64 |
| `dev` | bOS uCore nano and minimal | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `debug` | bOS uCore nano and minimal | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `tailscale` | bOS uCore nano and minimal | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `snapraid` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `mergerfs` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |

Bazzite is currently tested on x86_64 only. The CLI can be used on Bazzite
when its Fedora release matches the CLI image. Browser integration requires
the appropriate native messaging setup for your browser.

`dev` provides GCC and G++, Make, CMake, Ninja, Autotools, ccache and
Python packaging tools. `debug` provides GDB, strace, ltrace, perf,
Valgrind and elfutils. They can be installed together or independently.
The Fedora 45 locks are tested against nano. `dev`'s `glibc-devel` must
match the glibc in the base image.

## Build and install locally

On Fedora, install `just`, `podman`, `rpm`, `cpio`, `curl`, and `erofs-utils`.
Build with rootful Podman, or use `podman unshare` with rootless Podman so
ownership changes and EROFS creation run in the same namespace.

```sh
podman unshare just build 1password-cli
podman unshare just build 1password-gui
podman unshare just build dev
podman unshare just build debug
podman unshare just build tailscale
podman unshare just build snapraid
podman unshare just build mergerfs
```

Use `just targets` for supported builds. `just build 1password-cli aarch64`
selects the ARM RPM and reference image. You can also run `podman unshare just
build` from inside an extension directory. Builds verify the finished image
and write it to `dist/` at the repo root. Run `podman unshare just verify <name>
<image>` from the root to repeat those checks.

For a local install, copy the chosen image to
`/var/lib/extensions/<name>.raw` and reboot. On bOS,
`reload-sysext.service` applies the bundled sysusers and tmpfiles rules at
boot. For a live merge or on an upstream host without that service, run
`systemd-sysusers` and `systemd-tmpfiles --create` after the merge and before
using the extension.

The Tailscale extension starts `tailscaled.service` on boot. It copies the
vendor `/etc/default/tailscaled` only if the file is absent, and uses the
existing state in `/var/lib/tailscale`. Its vendor files can overlap the
baked-in `tailscale` RPM so you can stage it before moving to a base that
omits that package. Test the move on a host you can reach without Tailscale.

`snapraid` and `mergerfs` are independent. They ship the tools and do not
configure disks, mounts, or timers. The mergerfs RPM comes from the same
upstream release used by uCore; verify it against the upstream asset digest.

## CI and publishing with updex

Pushes, PRs, manual runs, and the daily schedule build all supported targets.
CI checks each result against the release. An identical image is left alone;
different contents under an existing filename fail the build and require a
revision bump. RPM updates still require a recipe change.

Run `just lint` with `jq`, `shellcheck` and `yamllint` installed to check the
Justfiles, their shell recipes, and workflow YAML.

`packages.<arch>.lock` records the Fedora release and each RPM's SHA-256 and
HTTPS URL. The 1Password vendor RPMs use `# Fedora any`; the build still checks
their RPM dependencies against the selected reference. Resolve the developer
and debug RPMs against nano's RPM database with weak dependencies off
and base packages excluded from the transaction. Use Fedora's updates archive
when a dependency must match the base. Verify RPM signatures before updating
the locks, and run `just check-rpm-locks` to compare shared packages. Bump the
recipe version or revision when changing the payload. Set
`UCORE_REFERENCE_IMAGE` to build against a different uCore image.

On `main`, each extension publishes its new images after all its architectures
pass and the publisher checks their build checksums. Pull requests build and
verify the images without publishing them.

Each rolling release is tagged with the extension name and serves its
`<name>.conf`, `SHA256SUMS`, and versioned `.raw` files. Updex selects images
by the host's Fedora version and architecture. Releases keep up to three package
revisions per Fedora release and architecture.

Single-RPM extensions use the RPM's version and release, for example
`mergerfs-2.42.0-1.fc44-45-x86-64.raw`. `fc44` comes from the RPM; the following
`45` identifies the host release. For a packaging change with the same RPM,
set `revision` to `1`, then `2` for the next rebuild, and drop it when the RPM
changes. This appends a numeric suffix, as in `2.42.0-1.fc44.1`. The `dev` and
`debug` bundles use a date and release number, such as `2026.12.23-1`.

For the one-time cutover from `.rN` filenames, move the old bOS images out of
`/var/lib/extensions.d` before updating with updex. Keep the images and their
previous symlink targets until the new images have booted successfully. Updex
can otherwise pick an old filename over the new one at the same RPM version.

Once the releases exist, add `/etc/updex/catalogs.d/bos.catalog` if your host
doesn't already ship it:

```ini
[Catalog]
SiteURL=https://github.com/bsherman/bos-sysexts/releases/download
ListURL=https://api.github.com/repos/bsherman/bos-sysexts/contents/
AllowUnsigned=yes
```

```sh
updex catalog list --repo bos
sudo updex catalog add bos/1password-cli --no-refresh
```

Reboot to activate the image and apply its system configuration. The
catalog also lists `bos/1password-gui`; install it only on Bazzite. On bOS
the updex timer stages subsequent updates for the next boot.

The build code is Apache-2.0. Portions adapted from fedora-sysexts are
credited in `sysext.just` and covered by `LICENSES/MIT.txt`.
