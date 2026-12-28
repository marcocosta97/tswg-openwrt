<h1 align="center"><img src=".github/wordmark.svg" width="264" alt="tswg-openwrt"></h1>
<p align="center">
  <strong>A port of Tailscale’s WireGuard kernel module for OpenWrt</strong><br>
  <a href="#architecture">Architecture</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#manual-build">Manual build</a> ·
  <a href="#removal">Removal</a> ·
  <a href="NOTICE.md">Sources &amp; licences</a>
</p>

tswg-openwrt pairs a port of [Tailscale’s experimental kernel module](https://github.com/tailscale/tailscale/pull/22267) with a compatible build of `tailscaled`. You keep the stock firmware and manage Tailscale from the GL.iNet panel.

## Architecture

The standard Linux client processes WireGuard packets in userspace. With `tswg`, the kernel encrypts and decrypts packets on direct connections. The daemon still manages keys, peer discovery and relays.

In preliminary Mango 2 tests with a direct connection to an exit node, tswg achieved throughput close to native WireGuard on the same router.

## Compatibility

The installer currently supports only the firmware build listed below. Pull requests for other OpenWrt devices are welcome.

| Tested device | Firmware | Kernel | Profile |
| --- | --- | --- | --- |
| GL.iNet Mango 2 (GL-MG1300) | 4.11.2 release1 build 1087 | 5.10.176 | [gl-mg1300/1087](targets/gl-mg1300/1087.json) |

> [!WARNING]
> **Experimental software. Use at your own risk.**
>
> Known limitations:
> - Only Tailscale client mode is supported.
> - The kernel path bypasses Tailscale’s userspace packet filter. The supervisor enforces a subset of inbound TCP and UDP rules.
> - Flushing the firewall can remove these rules.
> - No built-in kill switch is provided.

## Installation

1. **Connect over your LAN.** Open an SSH session as root using the router’s local IP address. Keep physical access to the router. An existing kill switch may block Internet access while Tailscale is off.

   If you use gl-tailscale-fix, disable its kill switches before turning off Tailscale. You can re-enable them once the tunnel is working.

2. **Turn off Tailscale** in the GL.iNet panel. Keep LAN sharing, WAN sharing and exit node advertising off. You can still use another device as an exit node.

3. **Install and enable tswg.** Run the installer on the router and review the summary before confirming.

   ```sh
   curl -fsSL https://tswg.mcosta.it/install.sh | sh
   ```

   Keep Tailscale off. Pause any automatic Tailscale updates before enabling tswg.

   ```sh
   tswg enable
   tswg status
   ```

   Expect `provider=alpha`, `boot=on` and `path=stopped`.

4. **Turn Tailscale back on** in GL.iNet. Sign in if prompted. On first sign-in, tswg creates a separate node that may need approval. Run `tswg status` again and look for `path=kernel`.

If you use an exit node, select it in the panel and check the public IP from a connected device.

<details>
<summary>Installer checks and local packages</summary>

The [installer](install.sh) checks the exact firmware and kernel before downloading. It verifies the package SHA-256, GL.iNet service files, crypto modules and available space. To preview the checks on the router without installing, run

```sh
curl -fsSL https://tswg.mcosta.it/install.sh | sh -s -- check
```

For a local installation, copy `install.sh` and the `.run` file from the same release to the router. Replace `package.run` with the actual filename.

```sh
sh install.sh install package.run
```

To verify the download on your computer without running the package, use `sh install.sh verify package.run`.

For unattended installation over SSH, run the following on your computer with the router’s LAN address. `--yes` skips only the confirmation prompt.

```sh
router=root@192.168.8.1
script=$(cat install.sh) &&
  ssh "$router" "set -- install --yes -; $script" < package.run
```

</details>

## Updating

Run `tswg update` from a local SSH session. An active tunnel will briefly stop. Check connectivity from a LAN device before running `tswg confirm` to remove the previous version. For an older installation, run the installer above again.

## Manual build

From a clean checkout on x86-64 Linux, run

```sh
./scripts/build.sh gl-mg1300/1087
```

The installer, package, matching sources and checksums are in `out/dist/`. Use a fresh `--out` directory for another build.

<details>
<summary>Build requirements and individual stages</summary>

Use a path without spaces. Install Python 3.9+, curl, GNU make, GCC, binutils, patch, tar, xz, gzip, Perl, bc, bison, flex, OpenSSL and ELF development headers.

```sh
./scripts/build.sh --step userspace gl-mg1300/1087
./scripts/build.sh --step kernel gl-mg1300/1087
./scripts/build.sh --step package gl-mg1300/1087
(cd out/dist && sha256sum -c SHA256SUMS)
```

</details>

## Stock Tailscale, Admon and gl-tailscale-fix

- The installer accepts both stock and Admon symlink layouts and checks the GL.iNet service files against known versions.
- GL.iNet’s built-in kill switch is separate from gl-tailscale-fix and may block LAN traffic when the exit node is unavailable.
- tswg leaves gl-tailscale-fix settings and kill switches unchanged.
- Before updating Tailscale, Admon, gl-tailscale-fix or the firmware, [disable tswg](#removal).

<details>
<summary>Separate identities and optional backup</summary>

The original login stays in `/etc/tailscale/` and the tswg login in `/etc/tswg/`. The new node may have a different IP address and need its own tags and permissions.

While enabled, tswg temporarily mounts its supervisor over the original executable. The original stays on flash. tswg records its version and SHA-256 in `/usr/libexec/tswg/.original`.

For an independent backup, use a trusted computer while the original provider is selected. Substitute your router’s LAN address.

```sh
router=root@192.168.8.1
ssh "$router" 'cat /usr/sbin/tailscaled' > tailscaled.original
ssh "$router" 'tailscale version | head -n 1; sha256sum /usr/sbin/tailscaled; ls -l /usr/sbin/tailscale*; cat /etc/glversion /etc/version.type /etc/version.build' > original.txt
```

Compare the saved file’s SHA-256 with the value in `original.txt`. Keep any authentication backups separate and encrypted.

</details>

## Removal

Disable any active kill switches before turning off Tailscale. Otherwise, LAN clients may lose Internet access and the controls may become unavailable until Tailscale is enabled again.

- **Pause the tunnel** by turning Tailscale off in GL.iNet. Turn it back on to resume with the same provider.
- **Restore stock or Admon** with Tailscale off. Run `tswg disable` and `tswg status`. Check for `provider=original` and `boot=off` before restarting Tailscale in GL.iNet. If the original checksum changed, check for an update first.
- **Remove tswg** with Tailscale off using `tswg uninstall`. Both saved identities are preserved. Turn Tailscale on in GL.iNet to use the original service.

If you integrate tswg-openwrt into another project, attribution to Marco Costa and a link to this repository are appreciated.
