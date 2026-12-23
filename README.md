# bos-sysexts

System extensions for [bOS](https://github.com/bsherman/bos), packaged from
pinned upstream RPMs as EROFS `.raw` images.

| Extension | Supported target | Build reference | Architectures |
| --- | --- | --- | --- |
| `1password-cli` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `1password-gui` | Bazzite | `ghcr.io/ublue-os/bazzite:stable` | x86_64 |
| `dev` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `debug` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `tailscale` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `snapraid` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |
| `mergerfs` | bOS uCore nano | `ghcr.io/bsherman/bos:ucore-nano` | x86_64, aarch64 |

uCore stable on x86_64 and aarch64 is the goal for server extensions.
Today their build and test reference is the bOS nano prototype. A compatible
Fedora release or a catalog listing does not extend that support to stock
uCore, uCore minimal, or Bazzite. Existing 1Password CLI installs on Bazzite
can keep using the catalog, but the CLI is only tested against nano.
Browser integration requires the appropriate native messaging setup.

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

## Install features on nano

While the definitions are being tested, install them under `/usr/local`.
The generated files start disabled. Updex writes enablement under `/etc`.
Neither nano nor bOS Bazzite needs a preconfigured bOS catalog.

```sh
mkdir -p dist
just features dist/sysupdate.bos.d
sudo install -d /usr/local/lib/sysupdate.bos.d
sudo install -m 0644 dist/sysupdate.bos.d/* /usr/local/lib/sysupdate.bos.d/
updex features list --component bos
sudo updex features enable snapraid --component bos --now --no-refresh
```

`just features` takes a new output directory under an existing parent.
Reboot to activate the staged images. The updex timer stages subsequent
updates for the next boot.

If you already installed bOS extensions through the catalog on nano, record
the enabled features and move `/etc/sysupdate.catalog-bos.d/` and
`/etc/updex/catalogs.d/bos.catalog` aside before enabling those features
again with `updex features enable <name> --component bos`. Leave the installed
images and links in place; same-named catalog
definitions take precedence until moved. For the one-time cutover from
`.rN` filenames, also move the old images out of `/var/lib/extensions.d`
before running `updex features update --component bos --no-refresh`.
Verify the new links before rebooting, and keep the old images and link
targets for rollback.

## CI and publishing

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
pass and the publisher checks their build checksums. Shared components publish
before dependent extensions. Pull requests build and verify the images.

Export `deploy_target` in each extension's Justfile. An exported `components` list names
the other extensions that must be installed with it. A component can set
`component_only := "yes"` to omit its own feature switch. The generated
transfer belongs to each feature that needs the component, so updex keeps
it while any of those features are enabled. Component RPMs are included in
the dependency check and their files in the runtime check, but the dependent
image does not ship them. Components must provide matching targets and
architectures and cannot declare their own component dependencies.

For tightly coupled nano extensions, set `release_id := "fedora"` and
`require_ucore_level := "yes"` once the nano reference advertises
`SYSEXT_LEVEL=ucore-<Fedora release>`. These images omit `VERSION_ID` in
the extension metadata so that systemd rejects hosts without that level.
The filename still includes the Fedora release for updex.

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

## Optional catalog setup

All releases retain their catalog `.conf` files. If you prefer the catalog,
create `/etc/updex/catalogs.d/bos.catalog`:

```ini
[Catalog]
SiteURL=https://github.com/bsherman/bos-sysexts/releases/download
ListURL=https://api.github.com/repos/bsherman/bos-sysexts/contents/
AllowUnsigned=yes
```

```sh
updex catalog list --repo bos
sudo updex catalog add bos/1password-gui --no-refresh
```

Reboot to activate the image. Use the feature definitions on nano for any
extension with shared components. Catalog entries install and update one
image at a time and do not express dependencies. Avoid adding a catalog
entry for an extension already managed by the nano feature definitions.

The build code is Apache-2.0. Portions adapted from fedora-sysexts are
credited in `sysext.just` and covered by `LICENSES/MIT.txt`.
