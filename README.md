<h1 align="center"><img src=".github/wordmark.svg" width="264" alt="tswg-openwrt"></h1>
<p align="center">
  <strong>A port of Tailscale’s WireGuard kernel module for OpenWrt</strong><br>
  Experimental alpha 1 · Linux 5.10.176
</p>
<p align="center">
  <a href="#architecture">Architecture</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#manual-build">Manual build</a> ·
  <a href="#removal">Removal</a> ·
  <a href="NOTICE.md">Sources &amp; licences</a>
</p>

This project ports `tswg.ko` from the [upstream Tailscale draft](https://github.com/tailscale/tailscale/pull/22267) to OpenWrt. It pairs an external kernel module with a compatible build of `tailscaled`. The stock firmware, kernel and native WireGuard installation stay in place.

## Architecture

The standard Linux Tailscale client reads packets from a TUN interface and processes WireGuard traffic in userspace. With `tswg`, the kernel handles packet encryption and decryption directly on a network interface. This avoids moving each packet between the kernel and the daemon on the direct path.

`tailscaled` still manages peer discovery, keys, endpoint selection and relays. On GL.iNet, the web panel controls a single daemon. The add-on uses a separate identity and preserves the original executable and login.

In preliminary tests on the GL.iNet Mango 2, throughput over a direct Tailscale connection was comparable to native WireGuard on the same router. The available network limited the comparison. Peak and sustained throughput remain unverified.

## Compatibility

The **GL.iNet Mango 2** is the first router tested on physical hardware. Pull requests for other OpenWrt devices are welcome. Please include the exact firmware build, kernel ABI and results for installation, traffic and rollback.

| Tested device | Firmware | Kernel | Profile |
| --- | --- | --- | --- |
| Mango 2 (GL-MG1300) | 4.11.2 release1 build 1087 | 5.10.176 | [gl-mg1300/1087](targets/gl-mg1300/1087.json) |

> [!WARNING]
> Use this alpha at your own risk and keep physical access to the router. The kernel path bypasses Tailscale’s userspace packet filter. The supervisor enforces a subset of inbound TCP and UDP rules. Flushing the firewall can remove those rules. There is no built-in kill switch if the exit route disappears.

## Installation

Turn off Tailscale in the GL.iNet panel. Leave LAN sharing, WAN sharing and advertising the router as an exit node off. Use a local SSH connection as root.

The [install script](install.sh) runs in the router’s built-in `sh`. It verifies the package digest, firmware, kernel ABI and GL.iNet service files before installing. The current package requires the multicall layout where `/usr/sbin/tailscale` points to `/usr/sbin/tailscaled`, over 52,000 KiB of free flash and over 34,000 KiB of available RAM after download.

**Alpha 1 is awaiting publication.** Once the release is available, run this on the router. Until then, use the [manual build](#manual-build) or a local copy of the package.

```sh
script=$(curl -fsSL --proto '=https' --proto-redir '=https' \
  https://tswg.mcosta.it/install.sh) &&
  sh -c "$script"
```

Installation leaves the add-on inactive. With Tailscale still off, enable it on the router and check its status.

```sh
tswg enable
tswg status
```

Expect `provider=alpha`, `boot=on` and `path=stopped`. Turn Tailscale on in GL.iNet, sign in with a separate router identity and choose an exit node. Run `tswg status` again. **`path=kernel`** confirms acceleration. Check the public IP from a LAN client to confirm exit routing. Interactive login and reboot with an active session still need testing.

## Manual build

<details>
<summary>Build the Mango 2 package from source</summary>

Start in the repository root. To build `tswg.ko` for firmware 1087, use an x86-64 Linux host with curl, GNU make, GCC, binutils, patch, tar, xz, gzip, Perl, Python 3, bc, bison, flex, OpenSSL and ELF development headers. Use a path without spaces. The build checks the [five pinned downloads](kernel/inputs), extracts the stock configuration, rebuilds the kernel symbol table and verifies the stripped module against the tested digest. Only the external module goes into the installer.

```sh
(
  set -eu
  mkdir -p out/inputs
  while read -r digest file url; do
    curl -fSL --proto '=https' --proto-redir '=https' -o "out/inputs/$file" "$url"
  done < kernel/inputs
  sh kernel/build.sh out/inputs out/build-1087
)
```

Use a fresh output directory for each build. If you already have the verified module, set `stock_module` below to its absolute path. For the userspace build, put [Tailscale Go 1.27.3](https://github.com/tailscale/go/releases/tag/build-7ef7b403648ac3a9481a6e88e8b894eff50b0167) on your PATH and set `tailscale` to the absolute path of the [pinned Tailscale checkout](https://github.com/tailscale/tailscale/tree/259bf03aa0a55c0e3e05ac722059d8f13ad4566a). Use Python 3.9 or later.

```sh
(
  set -eu
  project=$PWD
  stock_module="$project/out/build-1087/tswg.ko"
  out=$(mktemp -d)
  sup="$project/supervisor"
  cd "$tailscale"
  export CGO_ENABLED=0 GOTOOLCHAIN=local
  "$project/scripts/build-daemon.sh" "$out/tswgd"
  go test "$sup/alpha-policy.go" "$sup/alpha-policy_test.go"
  GOOS=linux GOARCH=mipsle GOMIPS=softfloat go build -trimpath -buildvcs=false \
    -ldflags='-s -w' -o "$out/agent" "$sup/alpha-policy.go" \
    "$sup/alpha-supervisor_linux.go" "$sup/mango-entry_linux.go"
  python3 -B "$project/scripts/build.py" "$stock_module" "$out/tswgd" "$out/agent" "$out/mango-1087-alpha1"
  echo "$out/mango-1087-alpha1.run"
)
```

</details>

**Install a local package.** From the repository root on your computer, set `package` to the path of `mango-1087-alpha1.run`. Adjust the router address if needed.

```sh
script=$(cat install.sh) &&
  ssh root@192.168.8.1 "set -- install -; $script" < "$package"
```

Return to [installation](#installation) to enable the add-on.

## Removal

Turn off Tailscale in GL.iNet, then run

```sh
tswg disable
tswg status
```

With `provider=original` and `boot=off`, you can restart the original service. Disable tswg before updating Tailscale or the firmware. To remove the add-on, run `tswg uninstall` with the service off. It preserves any saved alpha identity in `/etc/tswg`.
