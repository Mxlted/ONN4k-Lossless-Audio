#!/bin/sh
# Build and check the ARM32 vendor library without an NDK or device sysroot.
set -eu
case "$#:${1-}" in 0:|1:--install) ;; *) echo "usage: $0 [--install]" >&2; exit 2 ;; esac
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
name=libHwAudio_dtshd.so
compile() {
	"${CLANG:-clang}" --target=armv7a-linux-androideabi21 -marm -mfloat-abi=softfp \
		-O2 -std=c11 -fPIC -ffreestanding -fno-builtin -nostdlib -fuse-ld=lld \
		-shared -Wl,--no-undefined,-z,relro,-z,now,-z,noexecstack "$@"
}

# Only used at link time. Android supplies the real liblog.so.
compile -Wl,-soname,liblog.so -o "$tmp/liblog.so" stubs.c
compile -Wall -Wextra -Werror -Wl,-soname,$name -o "$tmp/$name" dtshd_passthrough.c -L"$tmp" -llog
"${LLVM_STRIP:-llvm-strip}" --strip-unneeded "$tmp/$name"
symbols() {
	"${LLVM_NM:-llvm-nm}" -D --just-symbol-name "$1" "$tmp/$name" | LC_ALL=C sort
}
[ "$(symbols --undefined-only)" = "__android_log_print" ] || { echo "Unexpected imports" >&2; exit 1; }
[ "$(symbols --defined-only)" = "$(printf '%s\n' dca_decoder_deinit dca_decoder_init dca_decoder_process dca_spdif_write_packet)" ] ||
	{ echo "Unexpected decoder ABI" >&2; exit 1; }

publish() {
	cp "$tmp/$name" "$1.new"
	chmod 0644 "$1.new"
	mv -f "$1.new" "$1"
	echo "Built $1"
}
publish "$name"
if [ "${1-}" = --install ]; then
	publish "../../module/hal/$name"
fi
