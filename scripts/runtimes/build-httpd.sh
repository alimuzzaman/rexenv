#!/bin/bash
# Build Apache httpd for Linux (x86_64, aarch64) — inside the ubuntu:22.04 build
# container that scripts/runtimes/linux-build.sh starts. Not meant to run anywhere else.
#
#   scripts/runtimes/build-httpd.sh <aarch64|x86_64> <out-dir>
#
# ─── Where this comes from ───────────────────────────────────────────────────
#
# A copy of rexenv/runtimes' scripts/build-httpd.sh (Apache-2.0, main at
# 1806a6eb), kept in this fork because the fork publishes its own Linux httpd:
# upstream's `httpd-linux-1` carries exactly the ten modules rexenv's conf loaded
# then, and QA sites on it answered `.htaccess: Invalid command 'Header'` with a
# 500 (xspeed-dev, 1 Dec 2026). The changes against upstream are the module list
# and the two compression libraries below; the rest is upstream's, unchanged.
#
# ─── The modules: the sixteen core/apache.rs loads ───────────────────────────
#
# mpm_event, unixd, authz_core, dir, mime, env, log_config, rewrite, proxy and
# proxy_fcgi run the site. headers, expires, setenvif, filter, deflate and brotli
# are what WordPress plugins write into `.htaccess` for caching and compression
# (Header, ExpiresByType, SetEnvIf, AddOutputFilterByType DEFLATE/BROTLI_COMPRESS);
# without them httpd refuses the whole `.htaccess` and the request is a 500.
# mod_filter is the easy one to miss: in 2.4 it, not core, defines
# AddOutputFilterByType — this script's first gate run, with deflate and brotli
# but no filter, answered every request with that 500. Still no
# mod_ssl or mod_http2: the edge terminates TLS and speaks HTTP/2, so there is no
# OpenSSL or nghttp2 anywhere in this artifact. `--enable-modules=none` builds
# exactly the sixteen and the gate below refuses a seventeenth.
#
# ─── zlib and brotli: static, inside the module that uses them ───────────────
#
# mod_deflate needs zlib and mod_brotli needs brotli's encoder. Both are built
# here as static, position-independent archives and linked INTO the module, so
# the artifact still NEEDS only glibc (elf_gate below): no libz.so.1 that a
# minimal image might lack, no libbrotlienc.so.1 that 22.04 has and a slim
# container does not. brotli's encoder calls into libbrotlicommon, and httpd's
# configure links `-lbrotlienc` alone, so the two archives are merged into one
# libbrotlienc.a; otherwise mod_brotli.so links with undefined symbols and fails
# only when httpd dlopen()s it.
#
# ─── The layout, kept identical to the macOS bottle's ────────────────────────
#
#   bin/httpd
#   lib/httpd/modules/mod_*.so          (the sixteen)
#   lib/libapr-1.so.0, lib/libaprutil-1.so.0
#   .bottle/etc/httpd/mime.types        (the bottle's odd path, kept on purpose)
#
# rexenv's `apache::Layout::for_os` gives every non-Windows OS the bottle layout,
# so matching it means Linux needs NO Layout arm in rexenv — the same conf text,
# the same holes, as macOS. The `.bottle/` path is ugly and costs nothing.
#
# ─── Linking: glibc + two bundled libraries via $ORIGIN ──────────────────────
#
# apr and apr-util ship as shared libraries beside the binary, found through
# RUNPATH $ORIGIN/../lib — the shape the macOS bundle has with @loader_path. Not
# static: the modules are dlopen()ed and resolve apr symbols from the process, and
# a static libapr inside httpd would carry only the objects httpd itself
# references, so a module needing one more would fail to load at a user's first
# request. PCRE2 and expat (apr-util's XML parser) are linked in static, so the
# closure is glibc + libcrypt.so.1 + those two. libtool writes an absolute RUNPATH
# into everything it links; patchelf replaces it with $ORIGIN — on our OWN fresh
# build, the gates read the result — so no path of this container survives.
#
# Compiled-in paths: the prefix is /opt/rexenv/httpd, a directory no user has.
# rexenv's conf sets ServerRoot, PidFile, DefaultRuntimeDir, ErrorLog and
# TypesConfig and passes -f, which covers every default `httpd -V` reports that
# this module set reads; the gate runs from an unrelated directory to prove it.
set -euo pipefail

ARCH="${1:?arch required: aarch64|x86_64}"
OUT="${2:?output dir required}"
HERE=/src
# shellcheck source=linux-common.sh
. "$HERE/scripts/linux-common.sh"

HTTPD_VERSION="${VERSION:-2.4.69}"
APR_VERSION=1.7.6
APR_UTIL_VERSION=1.6.5
PCRE2_VERSION=10.47
EXPAT_VERSION=2.9.0
ZLIB_VERSION=1.3.2
BROTLI_VERSION=1.2.1
# Digests: the ASF's own .sha256 beside each tarball (downloads.apache.org);
# PCRE2 and expat from the GitHub release assets' published digests.
case "$HTTPD_VERSION" in
  2.4.69) HTTPD_SHA256=c5e6ebc66e349b87d7fc6916ae7cc2a808ed348003de134cf9e9d89d3e2cc73d ;;
  *) fail "no pinned sha256 for httpd $HTTPD_VERSION — add the ASF's published .sha256" ;;
esac
APR_SHA256=49030d92d2575da735791b496dc322f3ce5cff9494779ba8cc28c7f46c5deb32
APR_UTIL_SHA256=96de1dd6f6a0476d2d2e7964926d8c1ddc3bb0e210e1b1812d3ba5a454a392e2
PCRE2_SHA256=c08ae2388ef333e8403e670ad70c0a11f1eed021fd88308d7e02f596fcd9dc16
EXPAT_SHA256=16afbb9cefead2aa278105cf27d9f597bde7fbf3dbb85015857ca7ca6a4e89ba
# zlib: the GitHub release asset's published digest (madler/zlib v1.3.2). brotli
# publishes no tarball of its own, only the tag archive; this is the digest
# Homebrew's formula pins for that archive (homebrew-core 62b56d1b).
ZLIB_SHA256=bb329a0a2cd0274d05519d61c667c062e06990d72e125ee2dfa8de64f0119d16
BROTLI_SHA256=98d35d11a78dc453aebb7d10c3748f3f73ff78c8267c0dc697b8631f67bf7e8f

# The sixteen, in rexenv's names (core/apache.rs MPM_MODULES + MODULES).
MODS=(mpm_event unixd authz_core dir mime env log_config rewrite proxy proxy_fcgi
      headers expires setenvif filter deflate brotli)
P=/opt/rexenv/httpd

assert_build_host "$ARCH"
say "toolchain"
# Deliberately NOT installed: libpcre2-dev, libexpat1-dev, uuid-dev, libssl-dev,
# zlib1g-dev, libbrotli-dev. Each would be found by a configure script and linked
# dynamically. cmake is brotli's build system.
apt_install build-essential ca-certificates curl file binutils patchelf cmake

WORK="$(mktemp -d)"
cd "$WORK"
say "fetch (verified against the published digests)"
ASF=https://archive.apache.org/dist
fetch_verified "$ASF/httpd/httpd-$HTTPD_VERSION.tar.bz2"        "httpd-$HTTPD_VERSION.tar.bz2"   "$HTTPD_SHA256"
fetch_verified "$ASF/apr/apr-$APR_VERSION.tar.bz2"              "apr-$APR_VERSION.tar.bz2"       "$APR_SHA256"
fetch_verified "$ASF/apr/apr-util-$APR_UTIL_VERSION.tar.bz2"    "apr-util-$APR_UTIL_VERSION.tar.bz2" "$APR_UTIL_SHA256"
fetch_verified "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-$PCRE2_VERSION/pcre2-$PCRE2_VERSION.tar.gz" \
  "pcre2-$PCRE2_VERSION.tar.gz" "$PCRE2_SHA256"
fetch_verified "https://github.com/libexpat/libexpat/releases/download/R_${EXPAT_VERSION//./_}/expat-$EXPAT_VERSION.tar.gz" \
  "expat-$EXPAT_VERSION.tar.gz" "$EXPAT_SHA256"
fetch_verified "https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.gz" \
  "zlib-$ZLIB_VERSION.tar.gz" "$ZLIB_SHA256"
fetch_verified "https://github.com/google/brotli/archive/refs/tags/v$BROTLI_VERSION.tar.gz" \
  "brotli-$BROTLI_VERSION.tar.gz" "$BROTLI_SHA256"
for f in httpd-$HTTPD_VERSION.tar.bz2 apr-$APR_VERSION.tar.bz2 apr-util-$APR_UTIL_VERSION.tar.bz2; do tar xjf "/cache/$f"; done
for f in pcre2-$PCRE2_VERSION.tar.gz expat-$EXPAT_VERSION.tar.gz zlib-$ZLIB_VERSION.tar.gz brotli-$BROTLI_VERSION.tar.gz; do
  tar xzf "/cache/$f"
done

run() {   # <log> <cmd…> — quiet on success, the tail on failure
  local log="$WORK/$1.log"; shift
  "$@" > "$log" 2>&1 || { tail -40 "$log"; fail "$(basename "$log" .log) failed"; }
}
DEPS="$WORK/deps"
say "expat $EXPAT_VERSION (static, PIC: it lands inside libaprutil.so)"
( cd "expat-$EXPAT_VERSION" && run expat-configure ./configure --prefix="$DEPS" --disable-shared --enable-static --with-pic \
    --without-docbook --without-examples --without-tests --without-xmlwf && run expat-make make -j"$JOBS" install )
say "pcre2 $PCRE2_VERSION (static)"
( cd "pcre2-$PCRE2_VERSION" && run pcre2-configure ./configure --prefix="$DEPS" --disable-shared --enable-static --with-pic \
    && run pcre2-make make -j"$JOBS" install )
say "zlib $ZLIB_VERSION (static, PIC: it lands inside mod_deflate.so)"
( cd "zlib-$ZLIB_VERSION" && CFLAGS="-O2 -fPIC" run zlib-configure ./configure --prefix="$DEPS" --static \
    && run zlib-make make -j"$JOBS" install )
say "brotli $BROTLI_VERSION (static, PIC: it lands inside mod_brotli.so)"
( cd "brotli-$BROTLI_VERSION" && run brotli-cmake cmake -S . -B out -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$DEPS" -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DBROTLI_DISABLE_TESTS=ON \
    && run brotli-make cmake --build out -j"$JOBS" && run brotli-install cmake --install out )
# One archive for the encoder and what it calls (the header says why).
( mkdir -p "$WORK/brotli-ar" && cd "$WORK/brotli-ar" \
    && ar x "$DEPS/lib/libbrotlienc.a" && ar x "$DEPS/lib/libbrotlicommon.a" \
    && rm -f "$DEPS/lib/libbrotlienc.a" && ar rcs "$DEPS/lib/libbrotlienc.a" ./*.o )
# No shared copy may exist for a configure script to prefer.
if ls "$DEPS"/lib/libz.so* "$DEPS"/lib/libbrotli*.so* >/dev/null 2>&1; then fail "a shared zlib or brotli was built"; fi
say "apr $APR_VERSION"
( cd "apr-$APR_VERSION" && run apr-configure ./configure --prefix="$P" --disable-static \
    && run apr-make make -j"$JOBS" && run apr-install make install )
say "apr-util $APR_UTIL_VERSION"
# Every optional backend off: no database drivers, no LDAP, no crypto, no DBM but
# the built-in SDBM. Nothing in the sixteen modules uses any of them.
( cd "apr-util-$APR_UTIL_VERSION" && run apu-configure ./configure --prefix="$P" --disable-static \
    --with-apr="$P/bin/apr-1-config" --with-expat="$DEPS" --without-crypto --without-ldap \
    --without-pgsql --without-mysql --without-sqlite2 --without-sqlite3 --without-oracle --without-freetds \
    --without-odbc --without-berkeley-db --without-gdbm --without-ndbm \
    && run apu-make make -j"$JOBS" && run apu-install make install )

say "httpd $HTTPD_VERSION"
cd "httpd-$HTTPD_VERSION"
SHARED="$(printf '%s ' "${MODS[@]}" | sed 's/mpm_event //')"
# --enable-modules=none is not enough on its own: enabling `proxy` turns on every
# proxy_* and lbmethod_* submodule with it (measured: 24 modules built where ten
# were asked for, mod_proxy_ftp and mod_proxy_uwsgi among them — both with CVEs in
# 2.4.69's own CHANGES). Each is switched off by name.
NO_PROXY_SUBMODULES=()
for m in proxy-connect proxy-ftp proxy-http proxy-scgi proxy-uwsgi proxy-fdpass proxy-wstunnel \
         proxy-ajp proxy-balancer proxy-express proxy-hcheck proxy-http2 \
         lbmethod-byrequests lbmethod-bytraffic lbmethod-bybusyness lbmethod-heartbeat; do
  NO_PROXY_SUBMODULES+=("--disable-$m")
done
# LIBS=-lm: the static brotli encoder calls log2(), and configure's link test of
# -lbrotlienc fails without libm (glibc's, so elf_gate allows it).
LIBS=-lm run httpd-configure ./configure --prefix="$P" "${NO_PROXY_SUBMODULES[@]}" \
  --libexecdir="$P/lib/httpd/modules" --sysconfdir="$P/etc/httpd" \
  --with-apr="$P/bin/apr-1-config" --with-apr-util="$P/bin/apu-1-config" \
  --with-pcre="$DEPS/bin/pcre2-config" --with-z="$DEPS" --with-brotli="$DEPS" \
  --enable-so --enable-modules=none --enable-mods-shared="$SHARED" \
  --with-mpm=event --enable-mpms-shared=event
run httpd-make make -j"$JOBS"
run httpd-install make install
cd "$WORK"

say "package"
PKG="$WORK/pkg"
mkdir -p "$PKG/bin" "$PKG/lib/httpd/modules" "$PKG/.bottle/etc/httpd"
cp "$P/bin/httpd" "$PKG/bin/httpd"
# By SONAME, as real files: the loader asks for libapr-1.so.0, and an archive
# rexenv unpacks should not have to carry symlinks.
for l in libapr-1 libaprutil-1; do
  so="$(readelf -d "$P/lib/$l.so" | awk -F'[][]' '/\(SONAME\)/{print $2}')"
  [ "$so" = "$l.so.0" ] || fail "$l SONAME is $so, expected $l.so.0"
  cp -L "$P/lib/$l.so" "$PKG/lib/$so"
done
for m in "${MODS[@]}"; do cp "$P/lib/httpd/modules/mod_$m.so" "$PKG/lib/httpd/modules/"; done
cp "$P/etc/httpd/mime.types" "$PKG/.bottle/etc/httpd/mime.types"
# Exactly the sixteen were BUILT, not merely copied: a seventeenth means the configure
# line no longer says what this header says.
BUILT="$(cd "$P/lib/httpd/modules" && ls mod_*.so | sort | tr '\n' ' ')"
WANT="$(printf 'mod_%s.so\n' "${MODS[@]}" | sort | tr '\n' ' ')"
[ "$BUILT" = "$WANT" ] || fail "built modules: $BUILT — want exactly: $WANT"

patchelf --set-rpath '$ORIGIN/../lib' "$PKG/bin/httpd"
patchelf --set-rpath '$ORIGIN' "$PKG/lib/libaprutil-1.so.0"
patchelf --remove-rpath "$PKG/lib/libapr-1.so.0"
for m in "$PKG"/lib/httpd/modules/*.so; do
  # A module that NEEDS apr directly finds it two levels up; one that does not
  # (the usual case — symbols come from the process) carries no RUNPATH at all.
  if has 'libapr' "$(readelf -d "$m" | awk -F'[][]' '/\(NEEDED\)/{print $2}')"; then
    patchelf --set-rpath '$ORIGIN/../..' "$m"
  else
    patchelf --remove-rpath "$m"
  fi
done
find "$PKG" -type f \( -name httpd -o -name '*.so*' \) -exec strip --strip-debug {} +

say "static gates (the clean-container gates run after, from linux-build.sh)"
mapfile -t ELFS < <(find "$PKG" -type f \( -name httpd -o -name '*.so*' \) | sort)
elf_gate 'libapr-1\.so\.0|libaprutil-1\.so\.0' "${ELFS[@]}"
# No OpenSSL, nghttp2, system zlib, brotli, pcre or expat — by NEEDED (above) and
# by what the binary admits to. The two compression modules must have taken their
# library in: an undefined Brotli/deflate symbol would only surface at dlopen.
for m in deflate brotli; do
  u="$(nm -D --undefined-only "$PKG/lib/httpd/modules/mod_$m.so" | awk '{print $NF}' | grep -E '^(Brotli|deflate|inflate|crc32)' || true)"
  [ -z "$u" ] || fail "mod_$m.so leaves $(tr "\n" " " <<<"$u")undefined: the static library was not linked in"
done
VV="$("$PKG/bin/httpd" -V)"
echo "$VV"
has "Apache/$HTTPD_VERSION " "$VV" || fail "wrong httpd version"
# Every compiled-in path is under the placeholder prefix, never this container's
# work tree. rexenv's conf overrides each one the sixteen modules read; the gate runs
# httpd from another directory to prove nothing else is consulted.
if grep -aF -- "$WORK" "${ELFS[@]}" >/dev/null; then fail "a binary embeds the build directory $WORK"; fi
has "HTTPD_ROOT=\"$P\"" "$VV" || fail "HTTPD_ROOT is not the placeholder prefix"

say "licences"
LIC="$WORK/lic/licenses"
mkdir -p "$LIC"
# Named LICENSE/NOTICE at the top, as the Windows release does (httpd-windows.yml
# asserts licenses/LICENSE) — the server's own terms first.
cp "httpd-$HTTPD_VERSION/LICENSE"        "$LIC/LICENSE"                 # Apache-2.0 (+ bundled-code notices)
cp "httpd-$HTTPD_VERSION/NOTICE"         "$LIC/NOTICE"
cp "apr-$APR_VERSION/LICENSE"            "$LIC/apr.LICENSE"             # Apache-2.0
cp "apr-$APR_VERSION/NOTICE"             "$LIC/apr.NOTICE"
cp "apr-util-$APR_UTIL_VERSION/LICENSE"  "$LIC/apr-util.LICENSE"        # Apache-2.0
cp "apr-util-$APR_UTIL_VERSION/NOTICE"   "$LIC/apr-util.NOTICE"
cp "pcre2-$PCRE2_VERSION/LICENCE.md"     "$LIC/pcre2.LICENCE.md"        # BSD-3
cp "pcre2-$PCRE2_VERSION/COPYING"        "$LIC/pcre2.COPYING"
cp "expat-$EXPAT_VERSION/COPYING"        "$LIC/expat.COPYING"           # MIT
cp "zlib-$ZLIB_VERSION/LICENSE"          "$LIC/zlib.LICENSE"            # Zlib
cp "brotli-$BROTLI_VERSION/LICENSE"      "$LIC/brotli.LICENSE"          # MIT
pack_licences "$OUT/licenses-httpd-$HTTPD_VERSION-linux-$ARCH.tar.gz" "$WORK/lic"

NAME="httpd-$HTTPD_VERSION-linux-$ARCH.tar.gz"
pack "$OUT/$NAME" "$PKG" .bottle bin lib
for f in "httpd-$HTTPD_VERSION.tar.bz2" "apr-$APR_VERSION.tar.bz2" "apr-util-$APR_UTIL_VERSION.tar.bz2" \
         "pcre2-$PCRE2_VERSION.tar.gz" "expat-$EXPAT_VERSION.tar.gz" "zlib-$ZLIB_VERSION.tar.gz" \
         "brotli-$BROTLI_VERSION.tar.gz"; do cp "/cache/$f" "$OUT/"; done
pack_build_scripts "$OUT/httpd-$HTTPD_VERSION-rexenv-build.tar.gz" httpd
checksum_out "$OUT" "$NAME" "licenses-httpd-$HTTPD_VERSION-linux-$ARCH.tar.gz"
echo "$NAME" > "$OUT/.artifact"
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" "$OUT"
ls -l "$OUT"
say "record"
echo "httpd $HTTPD_VERSION / apr $APR_VERSION / apr-util $APR_UTIL_VERSION / pcre2 $PCRE2_VERSION / expat $EXPAT_VERSION / zlib $ZLIB_VERSION / brotli $BROTLI_VERSION / linux / $ARCH / gcc $(gcc -dumpfullversion)"
