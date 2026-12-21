# bos-sysexts

System extensions for [bOS](https://github.com/bsherman/bos), packaged from
pinned upstream RPMs as EROFS `.raw` images.

| Extension | bOS hosts | Build reference | Architectures |
| --- | --- | --- | --- |
| `1password-cli` | uCore and Bazzite | `ghcr.io/ublue-os/ucore-minimal:lts` | x86_64, aarch64 |
| `1password-gui` | Bazzite | `ghcr.io/ublue-os/bazzite:stable` | x86_64 |

Bazzite is currently tested on x86_64 only. The CLI can be used on Bazzite
when its Fedora release matches the CLI image. Browser integration requires
the appropriate native messaging setup for your browser.

## Build and install locally

On Fedora, install `just`, `podman`, `rpm`, `cpio`, `curl`, and `erofs-utils`.
Build with rootful Podman, or use `podman unshare` with rootless Podman so
ownership changes and EROFS creation run in the same namespace.

```sh
podman unshare just build 1password-cli
podman unshare just build 1password-gui
```

Use `just targets` for supported builds. `just build 1password-cli aarch64`
selects the ARM RPM and reference image. You can also run `podman unshare just
build` from inside either extension directory. Builds verify the finished image
and write it to `dist/` at the repo root. Run `podman unshare just verify <name>
<image>` from the root to repeat those checks.

For a local install, copy the chosen image to
`/var/lib/extensions/<name>.raw` and reboot. On bOS,
`reload-sysext.service` applies the bundled sysusers and tmpfiles rules at
boot. For a live merge or on an upstream host without that service, run
`systemd-sysusers` and `systemd-tmpfiles --create` after the merge and before
using the extension.

## CI and publishing with updex

Pushes, PRs, and manual runs build all supported targets. The daily scheduled
run checks the pinned RPM, packaging files, Fedora release, and SELinux file
contexts for each target. It skips a matching verified build when the image
is already published. CI caches only a verification receipt, and RPM updates
still require a recipe change.

Successful builds on `main` publish automatically. Pull requests build and
verify the images without publishing them.

Each rolling release is tagged with the extension name and serves its
`<name>.conf`, `SHA256SUMS`, and versioned `.raw` files. Updex selects images
by the host's Fedora version and architecture. Releases keep three package
revisions per Fedora release and architecture. Bump `revision` in the recipe
when rebuilding a release with different packaging at the same RPM version.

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
