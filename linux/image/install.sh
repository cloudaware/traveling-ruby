#!/usr/bin/env bash
set -e
# shellcheck source=linux/image/functions.sh
source /tr_build/functions.sh

OPENSSL_VERSION=3.5.10
ZLIB_VERSION=1.4
MYSQL_LIB_VERSION=6.1.9
POSTGRESQL_VERSION=15.14
ICU_RELEASE_VERSION=78.1
ICU_FILE_VERSION=78.1
LIBSSH2_VERSION=1.11.1
LIBFFI_VERSION=3.5.2
LIBYAML_VERSION=0.2.5
MAKE_CONCURRENCY=10
ARCHITECTURE_BITS=64

### Install base software

echo "$ARCHITECTURE" >/ARCHITECTURE
# https://serverfault.com/questions/1161816/mirrorlist-centos-org-no-longer-resolve
# https://vault.centos.org/altarch/
sed -i s/mirror.centos.org/vault.centos.org/g /etc/yum.repos.d/*.repo
sed -i s/^#.*baseurl=http/baseurl=http/g /etc/yum.repos.d/*.repo
sed -i s/^mirrorlist=http/#mirrorlist=http/g /etc/yum.repos.d/*.repo

if [[ $ARCHITECTURE == "arm64" ]]; then
	sed -i 's|baseurl=http://vault.centos.org/centos/7/os/$basearch/|baseurl=https://vault.centos.org/altarch/7/sclo/aarch64/|g' /etc/yum.repos.d/*.repo
	find /etc/yum.repos.d/ -type f -exec sed -i 's|centos/7|altarch/7|g' {} +
fi
run yum install -y wget sudo readline-devel ncurses-devel s3cmd \
	perl perl-IPC-Cmd perl-Data-Dumper
# run yum install -y wget sudo readline-devel ncurses-devel s3cmd libyaml-devel libffi-devel
run mkdir -p /ccache
run create_user app "App" 1000
# run pip install awscli==1.19.2

### zlib
#
# The Holy Build Box base image ships its own static zlib under /hbb_shlib,
# which host scanners report by version. Build the pinned one into the same
# prefix so Ruby's zlib extension, and libssh2 and PostgreSQL below, link it
# instead. Static and PIC (STATICLIB_CFLAGS), like the other libraries here.
# /ZLIB_VERSION lets build-ruby.sh check what the zlib extension reports.

header "Installing zlib"
if ! grep -q "#define ZLIB_VERSION \"$ZLIB_VERSION\"" /hbb_shlib/include/zlib.h 2>/dev/null; then
	download_and_extract zlib-$ZLIB_VERSION.tar.gz \
		zlib-$ZLIB_VERSION \
		https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.gz

	(
		source /hbb_shlib/activate
		export CFLAGS="$STATICLIB_CFLAGS"
		unset LDFLAGS
		run ./configure --prefix=/hbb_shlib --static
		run make -j$MAKE_CONCURRENCY
		run make install
		# Linkers prefer .so over .a when both exist.
		run rm -f /hbb_shlib/lib/libz.so* /hbb_shlib/lib64/libz.so*
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf zlib-$ZLIB_VERSION
	run grep "#define ZLIB_VERSION " /hbb_shlib/include/zlib.h
else
	echo "zlib-$ZLIB_VERSION Already installed."
fi
echo "$ZLIB_VERSION" >/ZLIB_VERSION

### OpenSSL
#
# The Holy Build Box base image ships an older OpenSSL under /hbb_shlib.
# We build a patched OpenSSL here and install it into the same prefix so it
# overrides the base image copy. This MUST run before PostgreSQL and libssh2
# so they link against the updated library. OpenSSL's own defaults place the
# libs where the build expects them (lib64 on x86_64, lib on arm64).

header "Installing OpenSSL"
if ! /hbb_shlib/bin/openssl version 2>/dev/null | grep -q "$OPENSSL_VERSION"; then
	download_and_extract openssl-$OPENSSL_VERSION.tar.gz \
		openssl-$OPENSSL_VERSION \
		https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz

	(
		source /hbb_shlib/activate
		unset LDFLAGS
		# -fvisibility=hidden (from the HBB activate CFLAGS) hides libcrypto's
		# symbols and breaks linking of OpenSSL's own engines/providers, so
		# strip it the same way the Ruby build does.
		export CFLAGS="${CFLAGS//-fvisibility=hidden/}"
		export CXXFLAGS="${CXXFLAGS//-fvisibility=hidden/}"
		# Static-only: Traveling Ruby links OpenSSL statically into the
		# extensions (the sanity check rejects any non-system shared deps).
		run ./config --prefix=/hbb_shlib --openssldir=/hbb_shlib/ssl \
			no-shared no-tests
		run make -j$MAKE_CONCURRENCY
		run make install_sw
		# Drop the base image's shared OpenSSL so Ruby links our
		# static $OPENSSL_VERSION libs — linkers prefer .so over .a when both exist.
		run rm -f /hbb_shlib/lib/libssl.so* /hbb_shlib/lib/libcrypto.so* \
			/hbb_shlib/lib64/libssl.so* /hbb_shlib/lib64/libcrypto.so*
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf openssl-$OPENSSL_VERSION
	run /hbb_shlib/bin/openssl version
else
	echo "openssl-$OPENSSL_VERSION Already installed."
fi

### MySQL

header "Installing MySQL"
if [[ ! -e /hbb_shlib/lib/libmysqlclient.a ]]; then
	download_and_extract mysql-connector-c-$MYSQL_LIB_VERSION-src.tar.gz \
		mysql-connector-c-$MYSQL_LIB_VERSION-src \
		http://dev.mysql.com/get/Downloads/Connector-C/mysql-connector-c-$MYSQL_LIB_VERSION-src.tar.gz

	(
		source /hbb_shlib/activate
		run cmake -DCMAKE_INSTALL_PREFIX=/hbb_shlib \
			-DCMAKE_C_FLAGS="$STATICLIB_CFLAGS" \
			-DCMAKE_CXX_FLAGS="$STATICLIB_CFLAGS" \
			-DCMAKE_LDFLAGS="$LDFLAGS" \
			-DDISABLE_SHARED=1 \
			-DCMAKE_VERBOSE_MAKEFILE:BOOL=ON \
			.
		run make -j$MAKE_CONCURRENCY libmysql
		run make -C libmysql install
		run make -C include install
		run make -C scripts install
		# https://stackoverflow.com/a/44790834/11598969
		run sed -i 's|libs="$libs -l "|libs="$libs -l mysqlclient -lstdc++"|' /hbb_shlib/bin/mysql_config
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf mysql-connector-c-$MYSQL_LIB_VERSION-src
fi

### PostgreSQL

header "Installing PostgreSQL"
if [[ ! -e /hbb_shlib/lib/libpq.a ]]; then
	download_and_extract postgresql-$POSTGRESQL_VERSION.tar.bz2 \
		postgresql-$POSTGRESQL_VERSION \
		http://ftp.postgresql.org/pub/source/v$POSTGRESQL_VERSION/postgresql-$POSTGRESQL_VERSION.tar.bz2

	(
		source /hbb_shlib/activate
		export CFLAGS="$STATICLIB_CFLAGS"
		export CXXFLAGS="$STATICLIB_CFLAGS"
		run ./configure --prefix=/hbb_shlib
		# PostgreSQL's build system sometimes fails when building with
		# concurrency, so we don't do it.
		run make -C src/common
		run make -C src/backend
		run make -C src/interfaces/libpq
		run make -C src/interfaces/libpq install-strip
		run make -C src/include
		run make -C src/include install-strip
		run make -C src/bin/pg_config
		run make -C src/bin/pg_config install-strip

		run rm /hbb_shlib/lib/libpq.*
		run mkdir libpq-tmp
		echo "Entering libpq-tmp"
		cd libpq-tmp
		run ar -x ../src/interfaces/libpq/libpq.a
		run ar -x ../src/common/libpgcommon.a
		run ar -x ../src/port/libpgport.a
		run ar -qs /hbb_shlib/lib/libpq.a ./*.o
		run strip --strip-debug /hbb_shlib/lib/libpq.a
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf postgresql-$POSTGRESQL_VERSION
fi

### ICU

header "Installing ICU"
if [[ ! -e /hbb_shlib/lib/libicudata.a ]]; then
	download_and_extract icu4c-$ICU_FILE_VERSION-src.tgz \
		icu/source \
		https://github.com/unicode-org/icu/releases/download/release-$ICU_RELEASE_VERSION/icu4c-$ICU_FILE_VERSION-sources.tgz

	(
		source /hbb_shlib/activate
		export CFLAGS="$STATICLIB_CFLAGS -DU_CHARSET_IS_UTF8=1 -DU_USING_ICU_NAMESPACE=0"
		export CXXFLAGS="$STATICLIB_CXXFLAGS -DU_CHARSET_IS_UTF8=1 -DU_USING_ICU_NAMESPACE=0"
		unset LDFLAGS
		run ./configure --prefix=/hbb_shlib --disable-samples --disable-tests \
			--enable-static --disable-shared --with-library-bits=$ARCHITECTURE_BITS
		run make -j$MAKE_CONCURRENCY VERBOSE=1
		run make install -j$MAKE_CONCURRENCY
		run strip --strip-debug /hbb_shlib/lib/libicu*.a
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf icu
fi

### libssh2

header "Installing libssh2"
if [[ ! -e /hbb_shlib/lib/libssh2.a ]]; then
	download_and_extract libssh2-$LIBSSH2_VERSION.tar.gz \
		libssh2-$LIBSSH2_VERSION \
		http://www.libssh2.org/download/libssh2-$LIBSSH2_VERSION.tar.gz

	(
		source /hbb_shlib/activate
		export CFLAGS="$STATICLIB_CFLAGS"
		export CXXFLAGS="$STATICLIB_CXXFLAGS"
		unset LDFLAGS
		run ./configure --prefix=/hbb_shlib --enable-static --disable-shared \
			--with-openssl --with-libz --disable-examples-build --disable-debug
		run make -j$CONCURRENCY
		run make install-strip -j$CONCURRENCY
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf libssh2-$LIBSSH2_VERSION
fi

### libyaml

header "Installing libyaml"
if [[ ! -e /hbb_shlib/lib/libyaml.a ]]; then
	download_and_extract yaml-$LIBYAML_VERSION.tar.gz \
		yaml-$LIBYAML_VERSION \
		https://github.com/yaml/libyaml/releases/download/$LIBYAML_VERSION/yaml-$LIBYAML_VERSION.tar.gz

	(
		source /hbb_shlib/activate
		export CFLAGS="$STATICLIB_CFLAGS"
		export CXXFLAGS="$STATICLIB_CXXFLAGS"
		unset LDFLAGS
		header "libyaml - configure"
		run ./configure --prefix=/hbb_shlib --enable-static --disable-shared
		header "libyaml - make"
		find -name libyaml*
		run make -j$CONCURRENCY
		header "libyaml - post make"
		find -name libyaml*
		run ls
		header "libyaml - install-strip"
		find -name libyaml*
		run make install-strip -j$CONCURRENCY
		header "libyaml - post install-strip"
		find -name libyaml*
		run ls /hbb_shlib/lib/
		header "libyaml - strip --strip-debug"
		find -name libyaml*
		run strip --strip-debug /hbb_shlib/lib/libyaml.a
		header "libyaml - post strip --strip-debug /hbb_shlib/lib/libyaml.a"
		find -name libyaml*
		run ls /hbb_shlib/lib/
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	run rm -rf yaml-$LIBYAML_VERSION

else
	echo "yaml-$LIBYAML_VERSION Already installed."
fi

# ### libffi

# header "Installing libffi"

if [[ ! -e /hbb_shlib/lib64/libffi.a ]]; then
	download_and_extract yaml-$LIBFFI_VERSION.tar.gz \
		libffi-$LIBFFI_VERSION \
		https://github.com/libffi/libffi/releases/download/v$LIBFFI_VERSION/libffi-$LIBFFI_VERSION.tar.gz

	(
		source /hbb_shlib/activate
		export CFLAGS="$STATICLIB_CFLAGS"
		export CXXFLAGS="$STATICLIB_CXXFLAGS"

		unset LDFLAGS
		header "libffi - configure"
		## This works for libffi, but fiddle has an error
		# run ./configure --prefix=/hbb_shlib  --enable-static --enable-portable-binary --enable-shared


		## trying out for fiddle
		run ./configure --prefix=/hbb_shlib -disable-shared --enable-static \
			--with-pic=yes --disable-dependency-tracking --disable-docs



		header "libffi - make"
		run make -j$CONCURRENCY
		run ls
		header "libffi - install-strip"
		run make install-strip -j$CONCURRENCY
		header "libffi - ls /hbb_shlib/lib and /hbb_shlib/lib64"
		run ls /hbb_shlib/lib/
		run ls /hbb_shlib/lib64/
		header "libffi - strip --strip-debug"
		# run ar -qs /hbb_shlib/lib/libpq.a ./*.o
		# run strip --strip-debug /hbb_shlib/lib64/libffi.a
		# run strip --strip-debug /hbb_shlib/lib64/libffi.so
		# run strip --strip-debug /hbb_shlib/lib64/libffi.so.8
		# run strip --strip-debug /hbb_shlib/lib64/libffi.so.8.1.0
		header "libffi - ls /hbb_shlib/lib and /hbb_shlib/lib64"
		run ls /hbb_shlib/lib/
		run ls /hbb_shlib/lib64/
	)
	if [[ "$?" != 0 ]]; then false; fi

	echo "Leaving source directory"
	popd >/dev/null
	# run rm -rf libffi-$LIBFFI_VERSION

else
	echo "libffi-$LIBFFI_VERSION Already installed."
fi

run ls /hbb_shlib/lib/
run ls /hbb_shlib/lib64

# echo

### Cleanup

rm -rf /tr_build /tmp/*
yum clean all
