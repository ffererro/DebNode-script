# External services and software sources

The main installer modules and small runtime files are served from this fork after
`configure_repo.py` is run. These external dependencies remain by design:

| Use | Source | When contacted |
| --- | --- | --- |
| Debian packages | Configured Debian mirrors | Package installation and updates |
| Docker install script | `https://get.docker.com` | Only if Docker is missing |
| Docker images | Docker registry / image publishers | Pulling Remnawave, Caddy, and related images |
| Xray core releases | `api.github.com/repos/XTLS/Xray-core` and GitHub Releases | When the user requests an Xray update |
| RealiTLScanner | `github.com/XTLS/RealiTLScanner` releases | When the user requests that scanner |
| Cascade project source | `github.com/vernette/ss-zapret2` | Only when installing that optional cascade component |
| Optional menu tools | `saveksme/multitest`, `DonMatteoVPN/Reshala-Remnawave-Bedolaga`, `distillium/warp-native`, and `Chara-Freedom/vps-psiphon` | Only when the corresponding menu item is selected |
| Yandex CDN automation API | Existing default `https://script.yaroslav8133.ru:2053/ya`; override with `YA_API_BASE` | When the Yandex CDN menu is used; this option is left unchanged for now |
| Public IP checks | `api.ipify.org`, `ifconfig.me` | During selected diagnostics/configuration |
| DNS example | `dns.google` | Used by an example Xray config if selected |

The large StreamHub mask bundle is fetched from the previous distribution host
only by `scripts/bootstrap_release_assets.sh` during one-time migration. The
installer then reads that bundle from this repository's GitHub Release. Cascade
data keeps its original live upstream URLs.

The optional menu installers and other modules remain in place. The Yandex CDN
automation still uses its existing API endpoint. Its migration is deferred. The
previous maintainer's host is also used by the one-time large-asset migration
command.

For a strict offline or single-owner deployment, these dependencies also need
licensed mirrors or replacement implementations. This fork does not claim that
third-party projects or data are authored by its maintainer.
