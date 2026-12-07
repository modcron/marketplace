# Modcron marketplace

The catalogue a Modcron server lists and installs plugins from: one entry per plugin in `plugins/<id>.json`, assembled into a signed `catalogue.json`.

- **Where it is published:** the rolling GitHub release `catalogue` of this repository:
  `https://github.com/modcron/marketplace/releases/download/catalogue/` holds `catalogue.json` and `catalogue.json.sig`. A Modcron server fetches it from there by default.
- **Who is listed:** Modcron's own plugins only, for now. The entry format already carries a maintainer and a level (`official`, `reviewed`, `community`) so that others can be listed later. Nothing about listing other people's plugins is decided yet.
- **Trust:** every plugin version in the catalogue has a download address, a size and a SHA-256. A server checks the catalogue's Ed25519 signature against the public keys it trusts, then checks size, SHA-256 and the plugin's own id and version after every download. The catalogue's `sequence` only goes up, and it carries an expiry date 14 days after it was made. A server treats a catalogue past its expiry as stale: it says so, and still uses it. The maintainer re-signs it every week, so it should not get there.
- **Current signing key:** `ede27e7571ab6839` (full SHA-256 of the raw public key: `ede27e7571ab68399dc9d794e62e5c8c61d68d894b0b71599f53efc160d404c7`). A server has this key built in and can be given more keys in its settings. In this repository the public keys are in `keys/<key id>.pub.pem`; the key id is the first 16 hex characters of the SHA-256 of the raw 32-byte public key. The private key is a file on the maintainer's machine and is in no repository.

## Repository

| Path | What |
|---|---|
| `plugins/<id>.json` | one entry per plugin: maintainer, level, repository, node and service types, and the versions with their compatibility data, download address and SHA-256 |
| `keys/` | public keys a server may trust |
| `history/` | every signed catalogue that was published (`catalogue-<sequence>.json` and `.sig`) |
| `scripts/catalogue.py` | `check`, `build`, `add-version`, `verify` (Python 3 standard library plus the `openssl` command) |
| `scripts/sign.sh` | signs a catalogue with the key file named by `MODCRON_SIGNING_KEY` |
| `scripts/release-plugin.sh` | adds one released plugin version to the catalogue (needs the plugin's source and a Modcron checkout to build; `--dry-run` publishes nothing) |
| `scripts/republish.sh` | re-signs and publishes the catalogue from the current entries (new sequence, new expiry) and checks it from outside; run weekly so it never expires |
| `docs/FORMAT.md` | the format of the catalogue and its entries |

There is no CI in this repository: the scripts are run by hand by the maintainer.

## Checking a catalogue yourself

From a clone of this repository, with Python 3, `curl`, and OpenSSL 3 (Ed25519 signatures with `pkeyutl -rawin` need OpenSSL 3; older versions and the macOS system OpenSSL lack it):

```
curl -LO https://github.com/modcron/marketplace/releases/download/catalogue/catalogue.json
curl -LO https://github.com/modcron/marketplace/releases/download/catalogue/catalogue.json.sig
python3 scripts/catalogue.py verify catalogue.json catalogue.json.sig --keys keys --downloads
```

`--downloads` also downloads every listed jar and compares its size and SHA-256 with the catalogue.

## Licence

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). Copyright 2026 Luumo Factory Limited. The plugins listed have their own licences, in their own repositories.
