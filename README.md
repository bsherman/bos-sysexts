# bos-sysexts

System extensions for [bOS](https://github.com/bsherman/bos), packaged from
pinned upstream RPMs as EROFS `.raw` images.

[`extensions.list`](extensions.list) names every extension, its architectures
and the nano features that install it. `1password-gui` targets Bazzite and is
built against `ghcr.io/ublue-os/bazzite:stable`. All others target bOS uCore
nano and are built against `ghcr.io/bsherman/bos:ucore-nano`.

The server extensions are tested on bOS nano. The eventual target is uCore
stable on x86_64 and aarch64. `1password-gui` is tested on Bazzite and
requires native messaging setup for browser integration.

`dev` provides GCC and G++, Make, CMake, Ninja, Autotools, ccache, Python
packaging tools, and helpers such as ctags, cscope, expect and patchutils.
`debug` provides GDB, strace, ltrace, perf, Valgrind with its helpers, and
elfutils. They can be installed together or independently. `dev`'s
`glibc-devel` must match the glibc in the base image. Both also change some
[system defaults](#defaults-in-dev-and-debug).

Both support every bOS uCore image, and CI checks them against each one:

| Image | Architectures | `perl` extension |
| --- | --- | --- |
| `ucore-nano`, `ucore-minimal` | x86_64, aarch64 | needed |
| `ucore` | x86_64, aarch64 | left out |
| `ucore-hci` | x86_64 | left out |

`perl` holds the Perl runtime and `groff-base` that `dev`, `debug` and
`system-tools` share. It has no feature of its own: enabling any of the three
installs it. The catalog has no such link, so catalog users must add `bos/perl`
themselves alongside `bos/dev`, `bos/debug` or `bos/system-tools`. For a local
install, build and copy `perl` along with the image you want. All four require
the `SYSEXT_LEVEL` that bOS uCore images declare.

Leave `perl` out on an image that has its own Perl (`rpm -q perl-libs` finds
it), because the extension would replace files of that Perl. bOS images with
their own Perl do not offer it, and `dev` and `debug` use the Perl in the image.

## Defaults in `dev` and `debug`

These are Fedora's own defaults for the same packages. They apply after the
reboot that turns the extension on, in new login shells.

- `dev` makes `gcc`, `g++`, `cc` and `c++` use `ccache`. Each user's cache is in
  `~/.cache/ccache`.
- `debug` sets `DEBUGINFOD_URLS`, so tools can download debug symbols from
  Fedora's server, `https://debuginfod.fedoraproject.org/`. The server sees your
  IP address and the build IDs of the programs and libraries you debug. `gdb`
  asks before it downloads. Other tools, such as `valgrind`, do not ask.
- `debug` sets `kernel.yama.ptrace_scope = 0`, so `gdb -p` and `strace -p` work
  on your own processes without `sudo`. **This lets any process inspect and
  control the other processes of the same user**, including passwords and keys in
  their memory. It applies to every user and service on the host.

To turn a default off, use its command and reboot. Your choice stays through
reboots and extension updates.

```sh
# ccache by default
sudo ln -sfn /dev/null /etc/profile.d/ccache.sh
# Symbol downloads
sudo ln -sfn /dev/null /etc/profile.d/debuginfod.sh
# Access to your other processes
echo 'kernel.yama.ptrace_scope = 1' | sudo tee /etc/sysctl.d/50-ptrace.conf
```

For tcsh, do the same with `ccache.csh` and `debuginfod.csh`. One user can turn
off `ccache` with `export CCACHE_DISABLE=1` in `~/.bash_profile`.

The extensions link these files in `/etc` to `/usr/share/factory/etc`, and never
replace a file that is already there:

- `dev`: `profile.d/ccache.sh` and `.csh`
- `debug`: `profile.d/debuginfod.sh` and `.csh`, `debuginfod/elfutils.urls` and
  `.certpath`, `gdbinit`, and `gdbinit.d/valgrind-vgdb.py`

To use your own version, replace the link, for example with
`sudo install -m 0644 my-ccache.sh /etc/profile.d/ccache.sh`. A link that you
only delete comes back at the next boot. To go back to the default, delete your
file and reboot.

To remove `dev` or `debug`, disable its feature, delete its link and image, and
reboot. Its tools and defaults are then gone. The links stay in `/etc` but point
nowhere, and shells skip them. For example, with `debug`:

```sh
sudo updex features disable debug --component bos
sudo rm /var/lib/extensions/debug.raw /var/lib/extensions.d/debug-*.raw
```

## Build and install locally

On Fedora, install `just`, `podman`, `rpm`, `cpio`, `curl`, `binutils` and
`erofs-utils`.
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

`smartmontools` requires nano's `SYSEXT_LEVEL`. Once its first release is
published, updex installs it when either `smartmontools` or `snapraid` is
enabled. The extension provides `smartctl` and copies missing `smartd` defaults
into `/etc`. It leaves `smartd.service` disabled. For monitoring, review
`/etc/smartmontools/smartd.conf`, then run
`sudo systemctl enable --now smartd.service`. To turn it off, use
`sudo systemctl disable --now smartd.service`; systemd restarts it after a
plain `stop`.

`filesystem-tools` adds `duperemove`, exFAT tools and F2FS tools. It requires
nano's sysext level and leaves the base tools for ext4, XFS and Btrfs in place.

`archive-tools` adds `7z`, `lzip`, `unrar`, `unzip` and `zip`. It requires nano's
sysext level and ships the same packages that the other bOS images install.
`unrar` runs `unrar-free`: it unpacks RAR archives but cannot create them.
`unrar-free` takes a name ending in digits for one volume of a set and can
unpack a neighbour instead. `unrar` gives such a standalone archive a neutral
name in `/var/tmp` first, which `unrar` then shows in its messages. It uses a
hard link, or a copy where that is not possible.

`system-tools` adds `lm_sensors` and `usbutils`. `sensors` shows what the loaded
drivers report, and `lsusb` lists USB devices. The extension loads no kernel
modules and leaves `lm_sensors.service` and `fancontrol.service` disabled.

- To look for more sensors, run `sudo sensors-detect`. It probes the hardware
  and asks before each step. If it finds any and you let it write
  `/etc/sysconfig/lm_sensors`, it also enables `lm_sensors.service`, which loads
  those modules at every boot.
- If you already know the module, set `HWMON_MODULES="<module>"` in that file and
  run `sudo systemctl enable --now lm_sensors.service`.
- Before running `sensors-detect` again, turn the service off with
  `sudo systemctl disable --now lm_sensors.service`; systemd restarts it after a
  plain `stop`.
- For fan control, create `/etc/fancontrol` with `sudo pwmconfig` before you
  enable `fancontrol.service`.
- Put your own labels and limits in `/etc/sensors.d/`. Those files,
  `/etc/sensors3.conf`, `/etc/sysconfig/lm_sensors` and `/etc/fancontrol` stay
  when you turn the extension off, and apply again when you turn it back on.

`network-tools` adds `nmap` and `iperf3`. It requires nano's sysext level.
`socat` and `ipcalc` are already in nano. `nc` is `ncat`, the same program the
other bOS images select, and `netcat` is installed beside it. The extension
starts nothing: Fedora's `iperf3` ships no service, and a preset keeps
`iperf3.service` off if one appears. Run `iperf3 -s` when you want a server.

`libvirt` runs the virtual machines that `ucore-hci` runs, apart from
[what it leaves out](#what-libvirt-leaves-out). It adds QEMU/KVM, `virsh`,
`virt-install` and Cockpit's "Virtual machines" page, and requires nano's sysext
level. Enable the feature and reboot; `virsh -c qemu:///system` then works, with
a `default` NAT network. Members of the `libvirt` group can use it without
`sudo`. That amounts to root on the host, so add only trusted administrators.

- Guest definitions stay in `/etc/libvirt` and disks in `/var/lib/libvirt`.
  Disabling the extension keeps both.
- libvirt runs on its built-in defaults. To change them, copy a template from
  `/usr/share/factory/etc/libvirt/` to `/etc/libvirt/` and edit it.
- `virt-install` gives new guests a SPICE console, as on `ucore-hci`. Cockpit
  shows only VNC and serial consoles. Guests made in Cockpit use VNC. For
  others, Cockpit offers to replace SPICE, or you can use a viewer such as
  `virt-viewer` on your own computer.
- New UEFI guests from `virt-install` get a virtual TPM 2.0, which Windows 11
  needs. This takes a nano image that includes `swtpm`: check with
  `rpm -q swtpm-selinux`. On an older nano, guests are created without a TPM.
- TPM state is in `/var/lib/libvirt/swtpm`. Include it when you back up guests,
  because a guest that encrypts its disk may need it to boot.
- If the host is already on `192.168.122.0/24`, the `default` network will not
  start. Pick another subnet with `sudo virsh net-edit default`.

A host reboot cuts off running guests, as on `ucore-hci`. Guests set to autostart
come back, but lose anything they had not yet written to disk. To shut guests
down cleanly first, run:

```sh
printf 'ON_SHUTDOWN=shutdown\n' | sudo tee /etc/sysconfig/libvirt-guests
sudo systemctl add-wants libvirt-sysext.target libvirt-guests.service
sudo systemctl start libvirt-guests.service
```

Use `add-wants` as shown. After `systemctl enable`, the service would not start
at boot, because systemd plans the boot before it sees the extension.

### What `libvirt` leaves out

These would more than double the size of the image or have little use on a
server. Guests and pools that need them stay defined but do not start.

| Left out | What you see |
| --- | --- |
| 3D graphics (`accel3d`, SPICE `gl`, `egl-headless`) | `lacks any suitable 'virtio' video device frontend`, `No DRM render nodes available` or `Display 'egl-headless' is not available` |
| Guest windows on the host (`sdl`) | `Display 'sdl' is not available` |
| Ceph disks and pools | `Unknown driver 'rbd'`, `missing backend for pool type 9 (rbd)` |
| Gluster pools | `missing backend for pool type 11 (gluster)` |
| Guest sound played on the host (`<audio type='alsa'>`, `pulseaudio` and others) | QEMU crashes: `process exited while connecting to monitor` or `QEMU unexpectedly closed the monitor` |
| The single `libvirtd` daemon | `libvirtd.service` does not exist. The separate daemons, such as `virtqemud`, do its work. |

On aarch64, QEMU also has no QXL graphics, no VGA-compatible virtio graphics
(`virtio-vga`) and no VMware graphics (`vmvga`). New guests get plain virtio
graphics with a SPICE console. `virsh` refuses the others with messages such as
`does not support video model 'qxl'`.

For graphics, remove `accel3d` and `gl` with `sudo virsh edit <guest>`. For
sound, use `<audio id='1' type='spice'/>` or `type='none'`. Guests on Ceph need
`ucore-hci`.

### Move from `ucore-hci` to nano

Guests, networks, storage pools, secrets and TPM state stay on the host. The
switch does turn off autostart for the `default` network, and guests that use it
then fail to start. Prevent that on `ucore-hci`, before you switch:

```sh
sudo virsh net-autostart default --disable
sudo virsh net-autostart default
```

Shut your guests down, switch to nano and reboot. Then enable the `libvirt`
feature and reboot again. If you already switched, run this on nano instead, and
then start your guests:

```sh
sudo virsh net-autostart default
sudo virsh net-start default
```

### Remove `libvirt`

To remove the extension, disable its feature, delete its link and image, and
reboot. `disable` alone leaves it active, even after a reboot. libvirt and your
other extensions keep working until the reboot.

```sh
sudo updex features disable libvirt --component bos
sudo rm /var/lib/extensions/libvirt.raw /var/lib/extensions.d/libvirt-*.raw
```

Avoid `disable --now --force` here. It unmerges every extension on the host, and
libvirt disappears while guests are running. The others come back within a
second, or only after a reboot if you add `--no-refresh`.

`nfs-server` lets nano share folders over NFS. Nano itself has only the client.
The extension requires nano's sysext level. After you enable the feature and
reboot, no server runs and nothing is shared until you set it up:

```sh
sudo install -d -o core -g core /var/srv/share
echo '/var/srv/share 192.168.1.0/24(rw)' | sudo tee -a /etc/exports
sudo systemctl enable --now nfs-server.service
sudo firewall-cmd --permanent --add-service=nfs
sudo firewall-cmd --reload
```

Other hosts can then run `sudo mount -t nfs <server>:/var/srv/share /mnt`.

- Use the real path, under `/var`, in `/etc/exports` and on the clients. `/srv`,
  `/home` and `/mnt` are links on nano, and NFS clients cannot follow them.
- After you edit `/etc/exports`, run `sudo exportfs -ra`.
- To share a ZFS dataset, mount it under `/var` and set `sharenfs`, for example
  `sudo zfs set sharenfs='rw=@192.168.1.0/24' tank/data`.
- After the server starts, clients can wait about a minute for file locks. This
  gives clients from before the restart time to take their locks back.
- To stop sharing, run `sudo systemctl disable --now nfs-server.service`.

The firewall commands above are enough for NFSv4. NFSv3 needs more ports, and
two of them change at every start unless you set them:

```sh
sudo install -d /etc/nfs.conf.d
sudo tee /etc/nfs.conf.d/ports.conf <<'EOF'
[lockd]
port=32803
udp-port=32769
[statd]
port=662
EOF
sudo systemctl restart rpc-statd.service nfs-server.service
sudo firewall-cmd --permanent --add-service={rpc-bind,mountd}
sudo firewall-cmd --permanent --add-port={662/tcp,662/udp,32803/tcp,32769/udp}
sudo firewall-cmd --reload
```

To remove the extension, first run `sudo zfs set sharenfs=off <dataset>` for each
shared dataset. Otherwise `zfs-share.service` can fail at boot, because it needs
a tool from the extension. Then stop the server, disable the feature, delete its
link and image, and reboot. `/etc/exports` and `/var/lib/nfs` stay.

```sh
sudo systemctl disable --now nfs-server.service
sudo updex features disable nfs-server --component bos
sudo rm /var/lib/extensions/nfs-server.raw /var/lib/extensions.d/nfs-server-*.raw
```

`samba` adds the file server and user shares that the `ucore` image includes,
and that nano leaves out. It requires nano's sysext level. Nano already has the
Samba client libraries, through `cifs-utils`, `sssd` and `adcli`. This extension
matches that version and does not replace those files. Nothing listens until
you start the service: `smb.service`, `nmb.service` and `samba-bgqd.service`
stay disabled.

The extension stays merged only when that version matches the base. The check
runs at boot and whenever a refresh brings in another samba image. On a mismatch
the extension is unmerged and the file server is stopped. You see the server
commands and units disappear, `samba-sysext-abi@<image version>.service` in
`systemctl --failed`, and both versions in:

```sh
journalctl -b -u 'samba-sysext-abi@*'
```

CIFS, `sssd` and `adcli` keep using the client libraries in the base. To recover,
run a samba extension and a base with the same Samba version. After a base
update, install the extension built for it with
`sudo updex features update --component bos` and reboot; until one is published,
`sudo bootc rollback` and a reboot return to the previous base. Updex can also
fetch an extension that is newer than the base, which is refused in the same way
until you update the base. Your settings and passwords are kept. If you recover without a reboot, the
failed unit stays listed until the next one.

The stock `/etc/samba/smb.conf` comes from the base image. It has home and
printer shares, and no guest share. The extension adds
`/etc/samba/usershares.conf` only when that file is missing, the same file
`ucore` ships. It never rewrites a file that is already in `/etc/samba`.

Enable the feature and reboot, then:

```sh
sudo useradd -M -s /sbin/nologin shareuser
sudo smbpasswd -a shareuser
sudo mkdir -p /var/srv/share
sudo chown shareuser:shareuser /var/srv/share
printf '[share]\npath = /var/srv/share\nread only = no\nvalid users = shareuser\n' | \
    sudo tee -a /etc/samba/smb.conf
sudo semanage fcontext -a -t samba_share_t '/var/srv/share(/.*)?'
sudo restorecon -R /var/srv/share
sudo firewall-cmd --permanent --add-service=samba
sudo firewall-cmd --reload
sudo systemctl enable --now smb.service
```

`semanage` is in the base image. A share that is not labeled `samba_share_t` is
denied while SELinux is enforcing. To export a tree you cannot relabel, such as
a disk you do not manage, turn on the boolean instead and leave it on:

```sh
sudo setsebool -P samba_export_all_rw on
```

That boolean lets Samba read and write every file the service can reach. Prefer
a label on the share. `firewall-cmd` opens TCP 139 and 445 on the running
firewall zone. Without it, clients on another host are dropped.

`nmb.service` is only needed for old NetBIOS name browsing. SMB2 and SMB3
clients connect by address without it. `samba-bgqd.service` is the print queue.
Leave both disabled unless you use those.

User shares work as on `ucore`. Add the user to the `usershares` group, then
that user can publish a directory they own:

```sh
sudo usermod -aG usershares shareuser
sudo -u shareuser mkdir -p /var/srv/share/mine
sudo -u shareuser net usershare add mine /var/srv/share/mine '' 'shareuser:F'
```

`usershare allow guests = yes` is the `ucore` setting, so a user can pass
`guest_ok=y` to `net usershare add`. Until someone does, the server shares
nothing to guests. An anonymous login still succeeds and can list the share
names, but it cannot open a share that does not allow guests. To refuse the
listing too, set `restrict anonymous = 2` in the `[global]` section of
`/etc/samba/smb.conf` and restart `smb.service`.

Passwords are stored in `/var/lib/samba/private`, which the base image creates.
That directory and `/etc/samba` stay when you update the extension or turn it
off. To turn it off, disable the services first so a missing unit is not left
enabled, then remove the feature:

```sh
sudo systemctl disable --now smb.service nmb.service samba-bgqd.service
sudo updex features disable samba --component bos
sudo rm /var/lib/extensions/samba.raw /var/lib/extensions.d/samba-*.raw
```

Reboot. CIFS mounts, `sssd` and `adcli` keep using the client libraries in the
base image.

### For uCore

The base and this extension move together. Nano keeps the client stack at one
Samba version and does not install the server packages. `SYSEXT_LEVEL` stays
`ucore-45`: systemd compares that field as one exact string, and every uCore
extension for this Fedora release uses it, so it cannot name the Samba ABI.
The extension records the private symbol `smbd` requires
(`SAMBA_<version>_PRIVATE_SAMBA`) and compares it with the base when the
extension is activated: at boot, and when a refresh merges another image. The
check does not repeat for the same image, because the base cannot change without
a reboot.

When nano's client packages change, lock this extension to that version and
bump the dated release:

```sh
podman unshare just lock-rpms samba x86_64
podman unshare just lock-rpms samba aarch64
```

Publish the new extension together with the nano that carries the new packages.
A host that has only one of the two has no file server until it has both. On
nano those packages are currently 4.25.1.

- `samba-common`, `samba-client-libs`, `samba-core-libs`, `samba-ndr-libs`,
  `libwbclient`, `libsmbclient` and `libldb`. `cifs-utils`, `sssd` and `adcli`
  stay in the base and pull these in. The extension must not replace their
  files. `libtevent` stays in the base and moves with these packages; the
  extension does not replace it.
- `samba-common`'s `/etc/samba/smb.conf`, with no guest share, and its
  `printadmin` group.
- `/var/lib/samba/private`, mode `0700`, from the base tmpfiles. The password
  database lives there, not in the extension.
- SELinux policy that defines `smbd_t` and `samba_share_t`. That is
  `selinux-policy-targeted`. nano does not install `samba-selinux`.
- firewalld's `samba` service. It is already in the firewalld package.

Do not install the server packages in the base: `samba`,
`samba-common-tools`, `samba-dcerpc`, `samba-ldb-ldap-modules`, `samba-libs`
and `samba-usershares`. uCore's image currently ships those at 4.25.3. To move
that server into this extension, drop those packages, keep the client
libraries, and lock this extension to the client version in the image. The
extension brings `cups-libs` for the printer shares in the stock `smb.conf`;
the base does not need CUPS.

## Install features on nano

The files in `sysupdate.bos.d/` start disabled. Install them under
`/usr/local` for the prototype. Updex stores feature enablement under `/etc`.

```sh
sudo install -d /usr/local/lib/sysupdate.bos.d
sudo install -m 0644 sysupdate.bos.d/*.feature sysupdate.bos.d/*.transfer \
    /usr/local/lib/sysupdate.bos.d/
updex features list --component bos
sudo updex features enable snapraid --component bos --now --no-refresh
```

Reboot to activate the staged images. The updex timer stages subsequent
updates for the next boot. To refresh the definitions, repeat the copy and
remove any bOS definition files that are no longer in this directory.

Before updating `dev` or `debug` from `2026.12.23-1`, boot a nano image with
`SYSEXT_LEVEL=ucore-45` in `/usr/lib/os-release`, then copy the current
definitions. With older definitions, updex installs the new image without
`perl`. Keep a copy of the old image: `updex features rollback` cannot cross
this change, because `perl` has no older version. To go back, for example
with `dev`, point its link at the saved copy and reboot:

```sh
sudo updex features disable dev --component bos
sudo ln -sfn /var/lib/saved/dev-2026.12.23-1-45-x86-64.raw \
    /var/lib/extensions/dev.raw
```

If you used the catalog on nano, record the enabled features and move
`/etc/sysupdate.catalog-bos.d/` and `/etc/updex/catalogs.d/bos.catalog`
aside. Same-named catalog definitions take precedence. Leave the installed
images and links in place, then enable the same features again as shown above.

## CI and publishing

Pushes, PRs, manual runs, and the daily schedule build all supported targets.
CI checks each result against the release. An identical image is left alone;
different contents under an existing filename fail the build and require a
revision bump. RPM updates still require a recipe change.

Run `just lint` with `jq`, `shellcheck` and `yamllint` installed to check the
Justfiles, their shell recipes, and workflow YAML.

To add an extension, create its directory and add its line to `extensions.list`.
If nano offers it, add its definitions to `sysupdate.bos.d/` with the same
features. Lint does not compare those features with the list.

`packages.<arch>.lock` records the Fedora release and each RPM's SHA-256 and
HTTPS URL. The 1Password vendor RPMs use `# Fedora any`; the build still checks
their RPM dependencies against the selected reference. Resolve the developer
and debug RPMs against nano's RPM database with weak dependencies off
and base packages excluded from the transaction. Use Fedora's updates archive
when a dependency must match the base. Verify RPM signatures before updating
the locks, and run `just check-rpm-locks` to compare shared packages. Bump the
recipe version or revision when changing the payload.

The server extensions are built on nano, and `dev` and `debug` use that same
build on every uCore image. Set `UCORE_REFERENCE_IMAGE` only to build on a
different nano image. Do not build on a larger image, which can fail because it
already has some of the packages. Check `dev` and `debug` against it with
`check-images`, as shown below.

Nano extensions built from Fedora RPMs list the packages they want in
`fedora_packages` in their Justfile. After changing that list, or when nano
moves to a newer glibc, update both locks:

```sh
podman unshare just lock-rpms dev x86_64
podman unshare just lock-rpms dev aarch64
```

`dev`, `debug` and `system-tools` leave out whatever the `perl` lock already
has. When Perl changes, lock `perl` first, then the other three.

This requires DNF 5 and `jq` on a bootc or atomic Fedora host, such as nano.
On regular Fedora it fails, because the RPM database is in a different place.
The recipe resolves against nano's RPM database, verifies each download with
the Fedora key from nano, and replaces only the requested architecture's lock.
Review the RPM versions and bump the recipe version or revision if the payload
changes.

After building `dev` or `debug`, CI also builds them against the larger uCore
images and discards the result. Those images already have some of the same
packages, such as `llvm-libs`, and both copies must be the same version. To run
the check yourself, against all of them or only the ones you name:

```sh
podman unshare just check-images dev x86_64
podman unshare just check-images dev x86_64 ghcr.io/bsherman/bos:ucore
```

If it fails, nothing is published for that extension, nano included. The output
names the package, both versions and the `lock-rpms` command to run. If that
command leaves the lock as it was, the image has the older package. Rebuild the
image in [bos](https://github.com/bsherman/bos), then run the check again.

`libvirt` ships `swtpm-tools`, which must match nano's `swtpm` exactly. When nano
moves to a newer `swtpm`, the build stops with `swtpm-... is already installed`.
Run `lock-rpms` for `libvirt` on both architectures to fix it.

`nfs-server` ships `nfs-utils`, which must match nano's NFS client packages
exactly. When they differ, the build stops and names both versions. Run
`lock-rpms` for `nfs-server` on both architectures to fix it.

On `main`, each extension publishes its new images after all its architectures
pass and the publisher checks their build checksums. Pull requests build and
verify the images without publishing them.

Each rolling release is tagged with the extension name and serves its
`<name>.conf`, `SHA256SUMS`, `SHA256SUMS.gpg`, and versioned `.raw` files. Updex
selects images by the host's Fedora version and architecture. Releases keep up to
three package revisions per Fedora release and architecture.

The publish job signs `SHA256SUMS` with `SYSEXT_SIGNING_KEY`, a secret in the
`sysext-signing` environment that only `main` can use. The definitions still set
`Verify=false`, so hosts do not check the signature yet.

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

### When publishing stops

The job signs only images that it can trace: the run built them, the last valid
signature covers them, or [`trusted-images.sha256`](trusted-images.sha256) lists
them. If a release has any other image, the job names it and stops without
changing the release. This happens when someone changed the release, or when an
earlier run died before it finished.

If GitHub fails every upload right after the old `SHA256SUMS` was removed, the
release has no list. Servers then cannot download or update that extension until
a person has fixed it. Installed copies keep working.

The steps are the same in both cases. Replace `dev` with the extension:

1. Start a run. If its `Publish` job succeeds, you are done. Otherwise the job
   prints a line with the checksum and name of each image to check.

   ```sh
   gh workflow run build.yml --repo bsherman/bos-sysexts --ref main
   ```

2. For each image, find the push to `main` that introduced its version, and
   compare the checksum from that run. Runs keep their checksums for 30 days.

   ```sh
   gh run list --repo bsherman/bos-sysexts --workflow build.yml --branch main --event push
   gh run download <run-id> --repo bsherman/bos-sysexts --pattern 'dev-*' --dir dev-<run-id>
   cat dev-<run-id>/*/*.sha256
   ```

3. If it matches, add the printed line to `trusted-images.sha256` on `main`. When
   no image is left to add, the run for that push publishes.
4. If it does not match, find out who changed the release. Delete the image and
   start a run again. Do the same if you cannot check the image; servers then
   lose that version.

   ```sh
   gh release delete-asset dev <image> --repo bsherman/bos-sysexts
   ```

5. Check that the list and its signature are back:

   ```sh
   curl -fL https://github.com/bsherman/bos-sysexts/releases/download/dev/SHA256SUMS
   curl -fL -o /dev/null https://github.com/bsherman/bos-sysexts/releases/download/dev/SHA256SUMS.gpg
   ```

If the build says that a published image has different contents and the recipe
or its base did not change, check that image the same way.

An extension that needs `perl` also stops if the public `perl` release does not
have the current version. Fix `perl` first, then run the workflow again.

Before you replace the signing key, add every image that the releases list to
`trusted-images.sha256`. Signatures from the old key stop counting.

## Install through the catalog

Use the catalog for `1password-gui` on Bazzite. All releases also publish a
catalog `.conf` for manual setup. Create `/etc/updex/catalogs.d/bos.catalog`:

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

Reboot to activate the image. If you use the catalog on nano, keep each
extension under just one install method.

If `1password-gui` is missing from the KDE menu after the reboot, KDE may still
be using its saved list of apps. It keeps one list per user and may not notice an
app that came with an extension.

bOS KDE images published since 29 December 2026 (UTC) fix this: after the
reboot, KDE rebuilds the list when you log in, and the app's icon shows too. To
check that your image has the fix, run
`systemctl cat bos-kde-menu-refresh.service`. If the service is not found, update
bOS and reboot.

On other KDE systems, refresh the list as the logged-in user, without `sudo`. The
app may still have no icon after this.

```sh
kbuildsycoca6 --noincremental
```

This does not cover GNOME.

The build code is Apache-2.0. Portions adapted from fedora-sysexts are
credited in `sysext.just` and covered by `LICENSES/MIT.txt`.
