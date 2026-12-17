<div align="center">
  <img src="Flatpkg.svg" alt="Flatpkg Logo" width="120"/>

  <h1>Flatpkg</h1>

  <p>Flatpak for BSD.</p>

<a href="https://github.com/Poiesys/flatpkg/stargazers"><img src="https://img.shields.io/github/stars/Poiesys/flatpkg?style=flat&color=orange" alt="Stars"/></a>
<a href="https://github.com/Poiesys/flatpkg/blob/master/LICENSE"><img src="https://img.shields.io/badge/license-BSD--3--Clause-blue?style=flat" alt="License"/></a>

</div>

![flatpkg demo](.github/demo.gif)

Run **[Flatpak](https://github.com/flatpak/flatpak) Linux applications** on FreeBSD, end to end: install them
from Flatpak remotes, and run them sandboxed inside a per-launch
`jail(8)`, which is about as close to Flatpak's bubblewrap sandbox as FreeBSD currently gets.

[flatpkg does **not** run FreeBSD applications](https://news.ycombinator.com/item?id=30385924), and it does not
reimplement OSTree. For distribution it drives the **real `ostree`** (see ports folder).

## Setup

- Install flatpkg.

  <details>
  <summary>Installing from the ports tree</summary>

  <pre><code>make dist                       # package this checkout for the port
  cd ports/sysutils/flatpkg
  make install</code></pre>

  The port builds the Linux shims in a chroot from an already deployed
  `org.freedesktop.Sdk` (set `SDK_ROOT` to its `active` directory), so a clean
  host should use the source bootstrap below instead.

  </details>

  <details>
  <summary>Installing from the project's makefile</summary>

  <pre><code>sh scripts/bootstrap.sh          # native build, temporary SDK for shims, sudo install
  sh scripts/bootstrap.sh system   # same, plus enable and restart the root daemon</code></pre>

  The Linux shims are compiled by `org.freedesktop.Sdk` in a temporary chroot
  that mirrors the SDK as `/usr`; the compiler runs as you, not root.
  `scripts/shim-sdk.sh` fetches the SDK into a temporary `--user` store with
  its own daemon, builds the shims, and removes the store instead of installing
  the SDK into your real store or worldfile.  That needs two sysctls, which the
  bootstrap script sets:
  <pre><code>sudo sysctl vfs.usermount=1 security.bsd.unprivileged_chroot=1</code></pre>

  The native build is the ordinary <code>make</code> / <code>sudo make install</code>.
  After changing a shim source, rerun <code>sh scripts/shim-sdk.sh</code>; to
  compile against an SDK tree you already have, run <code>SDK_ROOT=/path/to/active make shims</code>.
  Without the sysctls the compiler falls back to `flatpak run`, which needs
  the system installation and its daemon instead.

  </details>

- Enable the flatpkg daemon via `service flatpkgd enable`, start it via `service flatpkgd start`.

  <details>
  <summary>Add yourself to the flatpkg group</summary>

  <pre><code>pw group mod flatpkg -m $USER</code></pre>

  </details>

- Adding the Flathub repo:

  <pre><code>flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo</code></pre>

You can use either flatpak or flatpkg as a command name.

## FAQ

<details style="margin-left: 2em;">
<summary><b>But why does it have a system daemon? Upstream flatpak doesn't have such a thing!</b></summary>

<br>

To the best of my knowledge, we need root for jails.

</details>

<details style="margin-left: 2em;">
<summary><b>I can't hear audio!</b></summary>

<br>

You'll probably need to set up pipewire/pulseaudio on your FreeBSD box, as that's what Linux apps use.

</details>

<details style="margin-left: 2em;">
<summary><b>Does this have any behaviour changes from upstream flatpak i should be aware of?</b></summary>

<br>

Due to personal preference, this implementation makes use of a worldfile, and the whole mechanisms of dependency resolution are very inspired by [Alpine Package Keeper](https://gitlab.alpinelinux.org/alpine/apk-tools). That is, every install/uninstall operation adds/removes the application from the "apps wanted by the user" list, then it checks what packages are needed for that list and installs/removes packages to match.
Every package change - install, uninstall, update or upgrade - calculates the delta, shows a table of changes and asks for confirmation.
That makes 'remove --unused' not needed and you won't accidentally end up with 30 runtimes you don't need anymore.
The world file is client state, not store metadata: flatpkg keeps its own under `clients/flatpkg/world`, and another client can keep different state (or none) in its own directory.

</details>

<details style="margin-left: 2em;">
<summary><b>How does this even work? Do i need to have the linuxulator set up in /compat/linux?</b></summary>

<br>

*On the surface*, the way FreeBSD's linuxulator and Flatpak work are pretty similar in some regards, and that is where the whole idea came from.
Both set up a custom linux userland apps expect, and run linux application on top of them. That is to say, you *don't* need /compat/linux set up, strictly speaking: because **we run the same userland Flatpak apps expect** in a linux jail, completely separate from whatever /compat/linux may or may not contain.

</details>

## Contributing

The AI policy and the notes on sending a change live in
[CONTRIBUTING.md](CONTRIBUTING.md).

## Watch later
I didn't read any of the code of these other projects, BUT i respect trying to tackle the same issue.
If you don't like my implementation for whatever reason, here are some projects i found that might suit you best, although i haven't tried them:

- [flatpak-freebsd](https://github.com/definitly486/flatpak-freebsd/tree/main): a python implementation that downloads the app and runtime, and allows you to run it. This doesn't seem to be using any kind of sandboxing (jails or whatever) so a daemon isn't needed.
- [flatvodka](https://github.com/Gamer100Dev/flatvodka): A rust implementation that seems to achieve a lot of what we do. Uses ubuntu for their ostree binary rather than compiling it natively, and seems to offer the ability to inject libraries into the jail for better compatibility.

## License
This project is under the terms of the [BSD 3-Clause License](LICENSE)

# Disclaimer
`flatpkg` is an independent project and is not affiliated with or endorsed by FreeBSD, the Flatpak project, Flathub, or their respective maintainers.
