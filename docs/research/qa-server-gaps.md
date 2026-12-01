# RexEnv server support for Miu QA

Based on the Q2 table and “Still missing” list from Miu's 1 Dec 2026 audit.
xspeed-dev runs `56fcd2f0` from `xs/public-alias`. The QA branch starts there.
RexEnv downloads the pinned httpd, PHP and Redis artifacts at runtime. The
previous Linux httpd and Redis come from `rexenv/runtimes` build releases.
The Linux CLI and FPM builds come from the same repository's static-php-cli
recipes.

| Gap | State in this fork | Why |
|---|---|---|
| Apache caching and compression modules | Implemented on `xs/qa-server-modules` | Linux x86_64 build passed. The owner still needs to publish the assets. |
| OpenLiteSpeed | Already in RexEnv on macOS and Linux | Miu's QA rig needs to allow it (§3). |
| Memcached server | Plan (§2.1) | Build, package and supervise a separate service |
| Memcached PHP extension | Plan (§2.2) | Rebuild static CLI and FPM packages and verify the Windows DLLs |
| Relay PHP extension | Plan (§2.3) | Use PHP that can load Relay's shared extension |
| Redis TLS | Plan (§2.4) | Build with OpenSSL, configure TLS and verify a PHP connection |
| Redis Sentinel and Cluster | Plan (§2.5) | Run and supervise multiple persistent processes |

## 1. Apache modules

`core/apache.rs` loads headers, expires, setenvif, filter, deflate and brotli
on macOS, Windows and Linux x86_64. In Apache 2.4, mod_filter provides
`AddOutputFilterByType`. The first Linux gate returned 500 without it.

- **Linux**: the fork builds its own httpd, `scripts/runtimes/build-httpd.sh`, a copy of
  `rexenv/runtimes`' script with the six modules and static zlib 1.3.2 + brotli 1.2.1
  linked into `mod_deflate.so` and `mod_brotli.so` (the artifact still needs only glibc).
  The gate starts the server in clean 22.04 and 24.04 containers and checks each module
  with requests through `.htaccess`. Both gates passed in xspeed-dev job
  `fa9c07c0621daf53bbea51f1b1ddfd22`. The new pin uses the pending fork release
  `httpd-linux-xs1`. An unmarked cache for the previous x86_64 artifact is refreshed
  on first resolve.
- **macOS**: Homebrew's httpd bottles (2.4.68, and 2.4.65 for macOS 13) already contain all
  six; the bundle's include list now takes them, plus a brotli bottle part for
  `mod_brotli`'s one Homebrew dependency. The httpd bundle's prepare receipt gained a
  content revision, so trees cached before this change are fetched again once.
- **Windows**: Apache Lounge's zip already ships all six, with `brotlienc.dll` and
  `z.dll` beside `httpd.exe`. No artifact change.

Linux aarch64 keeps the ten-module upstream bundle and its matching config.
Building the expanded bundle on a native aarch64 host and running the macOS and
Windows smoke checks are open in `docs/TODO.md`.

On xspeed-dev, `scripts/verify.sh` reported all green for the matching source
fingerprint (job `52f58525213b5c5480016f3d5e6982ce`): 1,722 library tests,
37 CLI tests, the example builds, Clippy, frontend checks and the native Linux
compile check. The Windows compile check was skipped because the toolchain
was unavailable. `linux_trees_check` passed with the staged bundle and generated
config in a separate Ubuntu 22.04 container (job
`cc9960c6cba7044755a62d4b742db1d8`). The release download will be checked after publishing.

## 2. Cache backends (plan)

### 2.1 Memcached server

RexEnv's Redis is the template: one shared server on a loopback port, configured by
argv, adopted after an app restart by its port plus the app-data path on its command
line (`core/redis.rs`, `core/db.rs` `Engine`).

1. Artifacts. Linux: build memcached 1.6.x with libevent static, in the same container
   pattern as `scripts/runtimes/` (glibc only, `$ORIGIN`-free, gated in clean 22.04/24.04).
   About half a day. macOS: a Homebrew bundle of the `memcached` and `libevent` bottles,
   like Redis. Windows: memcached has no upstream Windows build; refuse it with
   `Error::Unported` and a `PlatformWords` sentence, as OpenLiteSpeed does.
2. RexEnv. A `Memcached` arm beside `Redis` in `Engine`: a fixed port (pick one free in
   `docs/PORTS.md`, e.g. 11311, never 11211, which a developer's own memcached uses),
   `-l 127.0.0.1`, start/stop/adopt, the Services row, `rex` status, a ledger row for the
   loopback-only claim.
3. Release: the fork's own release tag, created by the owner.

Allow 2–3 days for the service lifecycle and platform checks.
[Memcached server guide](https://docs.memcached.org/serverguide/)

### 2.2 Memcached PHP extension

RexEnv's PHP is built by static-php-cli (`rexenv/runtimes` `scripts/build-php.sh`); on
Linux it is a fully static musl ELF, which cannot `dlopen()` an extension. So the
extension has to be compiled in: add `memcached` (static-php-cli builds it with
libmemcached) to `BASE_EXTS`, then rebuild and re-gate every pinned PHP (7.4.33 has its own
script) for macOS and Linux, both arches, and re-pin all of them. That is the whole PHP
release process for one extension, run in CI. Days, plus CI time the owner must approve.
A QA-only lane can test one rebuilt PHP version before the full matrix.
On Windows, pin the PECL x64 NTS DLL that matches each PHP minor, stage its
dependency DLLs, and enable it for CLI and php-cgi. Verify an actual
`Memcached` SET/GET in each enabled SAPI and the project's serializers.
[StaticPHP extension support](https://static-php.dev/en/guide/extensions.html),
[PECL Windows builds](https://pecl.php.net/package/memcached/3.4.0/windows)

### 2.3 Relay PHP extension (blocked)

Relay is published by Cache Tools as prebuilt shared objects per PHP minor, under its own
licence (closed source). Two blockers:

- RexEnv's Linux PHP is static and cannot load a shared extension, and Relay cannot be
  compiled in without its source.
- Redistribution terms would need checking before the fork ships it.

For a Miu QA lane, use a dynamically linked PHP build that Relay supports.
[Relay installation guide](https://relay.so/docs/1.x/installation)

### 2.4 Redis TLS

1. Build. In the Linux Redis script, `BUILD_TLS=yes` against a static OpenSSL 3.x (the
   MariaDB build already links OpenSSL 3.6.5 static), release with new digests. The macOS
   bottle already has TLS. About half a day.
2. Bind a TLS listener to loopback. Set `--tls-port`, `--tls-cert-file`,
   `--tls-key-file` and `--tls-ca-cert-file`. Use a certificate signed by
   RexEnv's CA with an IP SAN for 127.0.0.1. Renew it on the site's certificate
   schedule. Configure client certificates if the lane tests mutual TLS.
3. PHP side. Connect phpredis to `tls://127.0.0.1:<port>` using the CA in its
   stream context. Verify SET/GET and certificate rejection with an unrelated CA.

Allow 1–2 days for the portable build, certificate lifecycle, and a verified PHP connection.
A QA-only lane can test the build with a fixture CA before integrating the service lifecycle.
[Redis TLS documentation](https://redis.io/docs/latest/operate/oss_and_stack/management/security/encryption/)

### 2.5 Redis Sentinel and Cluster

No new binary: `redis-server --sentinel` and `cluster-enabled yes` are in every Redis
build, and `redis-cli --cluster create` sets up a cluster. What is missing is
orchestration. Run three primaries for Cluster, or six processes to test replica
failover, with a unique `cluster-config-file` for each node. Run a primary, replica
and three Sentinels with one writable config each for Sentinel failover. Give every
process its own port, state directory, adoption rule and status. Allow several days for
the lifecycle in `ServiceManager`.
[Redis Cluster guide](https://redis.io/docs/latest/manual/scaling/),
[Redis Sentinel guide](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/)

Cheaper for QA: a script in Miu or `xspeed-dev-setup` that starts the extra processes from
RexEnv's own `redis-server` binary on loopback ports for one run and stops them after.
That stays outside RexEnv and needs no RexEnv release.

## 3. OpenLiteSpeed

RexEnv ships OpenLiteSpeed 1.9.3 with LSCache on macOS and Linux. The
`rexenv/runtimes` release is `openlitespeed-1.9.3-1` (GPLv3, recorded in
`THIRD-PARTY-NOTICES.md`). RexEnv fetches it on the first site switch.

RexEnv accepts `rex site server <domain> openlitespeed`. Miu's audited QA rig
allows Apache and nginx in `lib/rig.mjs` and in the `qa_site_server` enum in
`lib/mcp-guard.mjs`. Add `openlitespeed` to both in Miu, then check switching,
resetting and an LSCache miss followed by a hit on an approved disposable site.
The first switch downloads OpenLiteSpeed on xspeed-dev.

## 4. Release and deploy on xspeed-dev

The x86_64 binary, licence bundle, source archives, build scripts and
`SHA256SUMS` are staged under
`/home/alim/rexenv-runtimes-out/httpd-linux-xs1/release` on xspeed-dev.
Verify the two RexEnv pins before publishing:

```text
ed8ed8ef511db53ee74ab8f8d4fa5a022595304a33b4c2ecea3cbb487a9fecd6  httpd-2.4.69-linux-x86_64.tar.gz
115c7d0282fe86b10551eaccc7298b166d2be861802ed4e46faf6d3beb844e39  licenses-httpd-2.4.69-linux-x86_64.tar.gz
```

The owner runs these commands from an authenticated office GitHub session with
the staged files. Confirm `xs/qa-server-modules` points to the reviewed commit.
Check the fork's **Release published** workflow before publishing. If active,
disable it for this publish because it targets upstream's Homebrew tap and
website. `--latest=false` leaves the app's latest release selection alone.

```bash
cd /home/alim/rexenv-runtimes-out/httpd-linux-xs1/release &&
sha256sum -c SHA256SUMS &&
gh release create httpd-linux-xs1 \
  --repo alimuzzaman/rexenv --target xs/qa-server-modules --latest=false \
  --title 'Apache httpd 2.4.69 for RexEnv QA (Linux x86_64)' \
  --notes 'Apache runtime for xspeed-dev QA. Adds headers, expires, setenvif, filter, deflate and Brotli.' \
  httpd-2.4.69-linux-x86_64.tar.gz licenses-httpd-2.4.69-linux-x86_64.tar.gz \
  httpd-2.4.69-rexenv-build.tar.gz httpd-2.4.69.tar.bz2 \
  apr-1.7.6.tar.bz2 apr-util-1.6.5.tar.bz2 pcre2-10.47.tar.gz \
  expat-2.9.0.tar.gz zlib-1.3.2.tar.gz brotli-1.2.1.tar.gz SHA256SUMS
```

1. On xspeed-dev, run `linux_trees_check` from a fresh container with the
   reviewed checkout. Use a clean app-data directory so the resolver downloads
   and checks both published assets. The container needs its own network and
   process namespaces because the example uses the engines' regular ports.
2. Build the reviewed commit's amd64 package on xspeed-dev in the Ubuntu 22.04
   build container. Run `pnpm install --frozen-lockfile` and
   `pnpm exec tauri build --bundles deb`. Keep the previous package available
   for rollback.
3. After the owner approves the deployment and Miu's queue is idle, install
   the package with `sudo dpkg -i <rexenv-amd64.deb>` and run
   `sudo systemctl restart rexenv-headless.service`. Confirm
   `sudo -u miu XDG_RUNTIME_DIR=/run/user/$(id -u miu) rex status` and
   `rex site list` with the same account and runtime directory. If an Apache
   site still has the old config, run `rex site restart <domain>` the same way.
   RexEnv downloads the new httpd on resolve and regenerates the config.
4. On an approved disposable QA site, check a stylesheet through the same
   edge URL Miu uses. Verify HTTP 200 and the expected header, expiration,
   gzip and Brotli responses through `.htaccess`. If the smoke check fails,
   restore the prior package, restart the service and check site health again.

`config/apache-qa-pr.rex.conf` is generated under RexEnv's app-data directory,
so the Miu repository needs no template edit. The generated Linux x86_64 config
adds these lines after `proxy_fcgi_module`:

```apache
LoadModule headers_module "lib/httpd/modules/mod_headers.so"
LoadModule expires_module "lib/httpd/modules/mod_expires.so"
LoadModule setenvif_module "lib/httpd/modules/mod_setenvif.so"
LoadModule filter_module "lib/httpd/modules/mod_filter.so"
LoadModule deflate_module "lib/httpd/modules/mod_deflate.so"
LoadModule brotli_module "lib/httpd/modules/mod_brotli.so"
```
