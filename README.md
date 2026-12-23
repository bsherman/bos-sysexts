# bos-sysexts

System extensions for [bOS](https://github.com/bsherman/bos), packaged from
pinned upstream RPMs as EROFS `.raw` images.

| Extension | bOS hosts | Build reference | Architectures |
| --- | --- | --- | --- |
| `1password-cli` | uCore and Bazzite | `ghcr.io/ublue-os/ucore-minimal:lts` | x86_64, aarch64 |
| `1password-gui` | Bazzite | `ghcr.io/ublue-os/bazzite:stable` | x86_64 |
| `dev` | bOS uCore nano and minimal | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `debug` | bOS uCore nano and minimal | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `tailscale` | bOS uCore nano and minimal | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `docker` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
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
podman unshare just build docker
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

`docker` uses Docker CE, containerd, Buildx, and Compose. After rebooting to
merge the extension, run `sudo systemctl enable --now docker.service` if you
want Docker to start at boot. The extension seeds `/etc/docker/daemon.json`
and `/etc/containerd/config.toml` only when they are absent. The default daemon
config enables SELinux labeling, and starting Docker loads the two Docker CE
SELinux deny modules. Those modules apply to the host's container policy and
remain installed if you remove the extension. Stop and disable `docker.service`
before removing the extension.

`snapraid` and `mergerfs` are independent. They ship the tools and do not
configure disks, mounts, or timers. The mergerfs RPM comes from the same
upstream release used by uCore; verify it against the upstream asset digest.

## CI and publishing with updex

Pushes, PRs, and manual runs build all supported targets. The daily scheduled
run checks the pinned RPMs, packaging files, Fedora release, and SELinux file
contexts for each target. It skips a matching verified build when the image
is already published. CI caches only a verification receipt, and RPM updates
still require a recipe change.

For extensions built from locked RPMs, `packages.<arch>.lock` records the
Fedora release and each RPM's SHA-256 and HTTPS URL. Resolve the developer and debug
RPMs against nano's RPM database with weak dependencies off
and base packages excluded from the transaction. Use Fedora's updates archive
when a dependency must match the base. Verify RPM signatures before updating
the locks, and run `just check-rpm-locks` to compare shared packages. Bump the
recipe version or revision when changing the payload. Set
`UCORE_REFERENCE_IMAGE` to build against a different uCore image.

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
