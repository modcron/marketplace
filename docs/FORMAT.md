# Catalogue format 1
`catalogue.json`: `{format: 1, generated, sequence, expires, signedBy, plugins: [entry...]}`; plugins without a released version are left out.
Signature `catalogue.json.sig`: `{"format":1,"keyId":"<16 hex>","alg":"Ed25519","sig":"<base64>"}`, `sig` = the raw 64-byte Ed25519 signature over the exact bytes of `catalogue.json`
(`openssl pkeyutl -sign -rawin`). `signedBy` = `keyId` = first 16 hex of SHA-256 of the raw 32-byte public key. A server ignores fields it doesn't know (so `reviewed` etc. can be added without a format 2). `expires`: 14 days after `generated`.

Entry: `id` (= the jar's `Modcron-Plugin-Id`), `name`, `description`, `family`, `maintainer {github, name}`, `level`, `repository` (owner/repo),
`licence` (SPDX), `nodeTypes[]`, `serviceTypes[]`, `versions[]` (newest first in the catalogue).
`family` groups plugins of one service or product (for example `google`). `level` is `official` (made and maintained by Modcron), `reviewed` or `community`; only `official` is used today, and a server carries it but does not act on it yet.
`url` in a download is `https://`; a relative path is resolved against the folder that holds `catalogue.json` (so a mirror or a USB copy can carry the jars beside it), and `file://` is for tests. `platform` is `any` today (other values: `linux-amd64`, `linux-arm64`, `linux-arm`).
Version: `version`, `tag`, `published`, `notes`, `compat`, `downloads[{platform, url, sha256, size}]`, `withdrawn` (null or `{at, reason, action: update|remove}`).
`compat`: `nodeApi {builtFor, min, testedUpTo, max}` (major.minor; `min` = `builtFor` under the server's rule: same major, plugin minor <= server minor; `max` null until a break is known),
`modcron {testedWith[]}` (information, not a gate), `platforms` (`any` or a list). `nativeAccess` (optional, `true` only): the plugin's jar says `Modcron-Plugin-Native-Access: true`, so its nodes start only if the operator has allowed its id on the server; read from the jar, never typed, and information for Browse (the server decides when it loads the jar). A listed version is never changed; a bad one is withdrawn and a new one released.
`builtFor`, `size`, `sha256` come from the jar, never typed by hand.
