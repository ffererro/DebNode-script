# APERTURE NODE — personal GitHub-hosted fork

This repository is prepared from the APERTURE NODE source snapshot inspected on
2026-12-15. Its shell modules and small runtime files are stored here so installs
no longer fetch the installer from the previous maintainer's host.

## Configure the repository URLs

The requested owner and repository are already configured as `ffererro/DebNode-script`.
If needed, from this directory run:

```sh
python3 scripts/configure_repo.py --owner ffererro --repo DebNode-script --branch main
```

Then commit and push the contents. Use a public repository for unauthenticated
installer downloads.

## Install on a Debian server

As root, install the small bootstrap requirements and start the menu:

```sh
apt-get update && apt-get install -y curl ca-certificates
bash <(curl -fLsS --proto '=https' --proto-redir '=https' \
  https://raw.githubusercontent.com/ffererro/DebNode-script/main/m.sh)
```

The installer downloads its `lib/` and `stage/` modules from this same repository.
The included presets, WAF template, blocklist snapshot, and decoy themes are also
served from this repository.

## Large release assets

GitHub's normal source tree is not suitable for the 474 MB StreamHub archive.
After creating the repository and signing into GitHub CLI on a machine with
enough free disk space, run:

```sh
scripts/bootstrap_release_assets.sh ffererro DebNode-script runtime-assets-v1
```

This one-time migration command downloads the mask bundle from the previous
distribution host and uploads it to a Release in your repository. New server
installs read it from your GitHub Release. Cascade data keeps its original live
upstream URLs so its update behavior is unchanged.

## Yandex CDN

The Yandex CDN module and its menu behavior are left as in the source snapshot.
Its existing API dependency is documented in [UPSTREAMS.md](UPSTREAMS.md). The
custom API work is deferred; the installer does not point to the new
`scripts.cabinetbed.fun` service.

External dependencies remain for the optional installers and update features:
Debian package mirrors, Docker's official installer and container registry,
Remnawave images, Xray and RealiTLScanner releases, the ss-zapret2 repository,
AntiScanner feeds, public IP lookup services, and the one-time large-asset
migration. Review [UPSTREAMS.md](UPSTREAMS.md) before using or redistributing
those parts.

## External dependencies

See [UPSTREAMS.md](UPSTREAMS.md) for each remaining service and when the installer contacts it.

## Ownership and permission

See [NOTICE.md](NOTICE.md). The source snapshot had no LICENSE file. The
maintainer's reported verbal permission is recorded, and upstream attribution is
preserved. Add a license only after confirming the permission scope, including
for the themes and mirrored runtime data.

## Contents

- `m.sh`, `lib/`, `stage/`: interactive installer and modules
- `presets/`, `decoys/`, `waf/`: small runtime files hosted as raw repository files
- `mask/VERSION`: version marker; the matching archive is a Release asset
- `scripts/configure_repo.py`: substitutes your GitHub repository address
- `scripts/bootstrap_release_assets.sh`: one-time Release asset migration
