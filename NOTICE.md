# Sources and licences

## Project code

Copyright (c) 2026 Marco Costa. The original supervisor, scripts, packaging, profiles, tests and documentation use the [BSD 3-Clause licence](LICENSE). Retain the copyright notice, conditions and disclaimer in source redistributions and reproduce them in the documentation or accompanying materials for binary redistributions.

## Kernel module

The port adapts [Tailscale's tswg draft](https://github.com/tailscale/tailscale/tree/259bf03aa0a55c0e3e05ac722059d8f13ad4566a/kernel/linux) to [WireGuard in Linux 5.10.176](https://github.com/gregkh/linux/tree/ca9787bdecfa2174b0a169a54916e22b89b0ef5b/drivers/net/wireguard). Copyright (C) 2015-2019 Jason A. Donenfeld. The patches and resulting module use [GPL version 2 only](LICENSES/GPL-2.0). Upstream file notices remain in place. See [Linux COPYING](LICENSES/Linux-COPYING) and the [Tailscale kernel licence](LICENSES/Tailscale-kernel-LICENSE).

The shared `include/uapi/linux/tswg.h` header retains the upstream choice of [GPL version 2](LICENSES/GPL-2.0) with the [Linux syscall exception](LICENSES/Linux-syscall-note) or [BSD 3-Clause](LICENSES/BSD-3-Clause).

Distribute the matching source archive alongside the installer. It contains the patched WireGuard source, Makefile, patches, build and installation scripts and [platform inputs](kernel/ramips-22.03.4/inputs), [configuration pin](targets/gl-mg1300/1087.json) and [userspace inputs](scripts/inputs). The Linux and OpenWrt trees, SDK, builder snapshot and GL.iNet configuration package are separate downloads. Their respective terms apply.

From the Git checkout used for the build, run `python3 -B scripts/source.py gl-mg1300/1087 /path/to/linux.tar.gz out/mango-1087-alpha1-source.tar.gz`. This exports the committed project at HEAD and stages the module under `tswg/` from the verified Linux archive.

The reconstruction targets the external module on firmware 1087. The public kernel tree lacks GL_HW_CHECK and EIP93 options present in the vendor configuration. Keep the stock kernel and use only the verified module for this profile.

## Userspace binaries

The daemon and supervisor use [Tailscale](https://github.com/tailscale/tailscale/tree/d2641f8fb86254fe12d145ff57e6846603ef0257) with [tswg changes](https://github.com/tailscale/tailscale/tree/259bf03aa0a55c0e3e05ac722059d8f13ad4566a) under its [BSD 3-Clause licence](LICENSES/Tailscale-BSD-3-Clause) and the [Tailscale Go toolchain](https://github.com/tailscale/go/tree/ee691292343f9e120054d09de48b27f42af2af6c). The [Go component notices](LICENSES/Go-dependencies.txt) cover the toolchain, linked modules and additional package notices for the pinned Linux MIPSLE binaries, including [Tailscale's WireGuard fork](https://github.com/tailscale/wireguard-go/blob/5d2f71d368893e2a40c8e58ebedce5ebc42d0d00/LICENSE).

The installer places the notices and licence texts in `/usr/libexec/tswg/NOTICE`.
