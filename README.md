# Timmo Packages

Public Arch Linux, Fedora and Debian packages for projects maintained under
`timmo001`, served from `packages.timmo.dev`. The Arch repository overlays the
same package names maintained through AUR, so `-git`, `-bin`, and un-suffixed
channels keep their existing meaning. AUR remains an independent source-build
fallback.

## Client configuration

Verify the full fingerprint in `keys/FINGERPRINT` before trusting the key.

```bash
curl -fsSLO https://packages.timmo.dev/timmo-arch-repo.asc
pacman-key --add timmo-arch-repo.asc
pacman-key --finger <full-fingerprint>
pacman-key --lsign-key <full-fingerprint>
```

Add the repository before other repository sections in `/etc/pacman.conf`:

```ini
[timmo]
SigLevel = PackageRequired DatabaseOptional TrustedOnly
Server = https://packages.timmo.dev/$arch
```

Run a full upgrade when refreshing package databases:

```bash
pacman -Syu
```

These are unofficial packages and are not supported by Arch Linux.

## Fedora and other RPM distributions

Packages allowlisted for RPM are also published, signed with the same key, to
`packages.timmo.dev/rpm`. DNF checks both the packages and the repository
metadata against the key:

```bash
sudo curl -fsSL -o /etc/yum.repos.d/timmo.repo https://packages.timmo.dev/rpm/timmo.repo
sudo dnf install <package>
```

The key is ed25519, which RHEL 8's rpm can't check.

## Debian, Ubuntu and other APT distributions

Packages allowlisted for APT are published to `packages.timmo.dev/apt`, in a
single `stable` suite. APT checks them through the signed `InRelease`:

```bash
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL -o /etc/apt/keyrings/timmo.asc https://packages.timmo.dev/timmo-arch-repo.asc
sudo curl -fsSL -o /etc/apt/sources.list.d/timmo.sources https://packages.timmo.dev/apt/timmo.sources
sudo apt update
sudo apt install <package>
```

## Operations

- [Bootstrap](docs/bootstrap.md)
- [Cache policy](docs/cache-policy.md)
- [Publication](docs/operations.md)
- [Recovery](docs/recovery.md)
- [Security](SECURITY.md)
