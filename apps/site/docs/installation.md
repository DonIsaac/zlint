---
sidebar_position: 1
---

# Installation

The fastest way to install ZLint is with our installation scripts for [Linux/macOS](https://github.com/donisaac/zlint/blob/main/tasks/install.sh) and [Windows](https://github.com/donisaac/zlint/blob/main/tasks/install.ps1).

## Linux/macOS

```sh
curl -fsSL https://raw.githubusercontent.com/DonIsaac/zlint/refs/heads/main/tasks/install.sh | bash
```

This installs `zlint` to `~/.local/bin` or `/usr/local/bin`, depending on your setup. To install it somewhere else, set `ZLINT_INSTALL_DIR`.

## Windows

```ps1
Invoke-WebRequest -Uri "https://raw.githubusercontent.com/DonIsaac/zlint/refs/heads/main/tasks/install.ps1" | Invoke-Expression
```

The scripts verify the downloaded binary against the SHA-256 digest GitHub publishes for the release before installing it, and abort on any mismatch.

To additionally verify a binary's build provenance, use the [GitHub CLI](https://cli.github.com/):

```sh
gh attestation verify <path-to-zlint> --repo DonIsaac/zlint
```

## Updating

Update a direct binary installation to the latest stable release with:

```sh
zlint update
```

## Manual Installation

Each release is available on the [releases page](https://github.com/DonIsaac/zlint/releases/latest).
Click on the correct binary for your platform to download it.

## Building from Source

Clone this repo and compile the project with [Zig](https://ziglang.org/)'s build
system.

```zig
zig build --release=safe
```

:::tip
Full setup instructions are available [here](./contributing/index.mdx).
:::
