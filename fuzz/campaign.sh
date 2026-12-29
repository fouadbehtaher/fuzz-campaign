#!/usr/bin/env bash
# All campaign logic in one file so the repository stays small and reviewable.
# Usage: campaign.sh <build|seed|gate|fuzz|summarise|annotate-crashes|encrypt> <target> <work> <out> [budget]
set -euo pipefail
trap 'echo "::error::campaign.sh failed at line $LINENO: $BASH_COMMAND"' ERR
MODE="$1"; TARGET="$2"; WORK="$3"; OUT="$4"; BUDGET="${5:-0}"
mkdir -p "$WORK" "$OUT/bin" "$OUT/logs" "$OUT/corpus" "$OUT/crashes"

djvulibre_build() {
  cd "$WORK"
  [ -d djvulibre-3.5.30 ] || {
    curl -fsSL -o djvulibre.tar.gz \
      "https://downloads.sourceforge.net/project/djvu/DjVuLibre/3.5.30/djvulibre-3.5.30.tar.gz"
    tar xzf djvulibre.tar.gz
  }
  cd djvulibre-3.5.30
  export CC=afl-clang-fast CXX=afl-clang-fast++
  export CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address"
  export CXXFLAGS="$CFLAGS" LDFLAGS="-fsanitize=address"
  [ -f Makefile ] || ./configure --disable-shared --disable-desktopfiles --disable-xmltools \
    --without-x --prefix="$WORK/djv-prefix" > "$OUT/logs/configure.log" 2>&1
  make -j"$(nproc)" > "$OUT/logs/build.log" 2>&1
  if [ -x tools/ddjvu ]; then cp tools/ddjvu "$OUT/bin/ddjvu"; else cp libdjvu/.libs/ddjvu "$OUT/bin/ddjvu"; fi
  printf '#!/bin/sh\nexec "$(dirname "$0")/ddjvu" -format=ppm "$1" /dev/null\n' > "$OUT/bin/fuzz_target"
  chmod +x "$OUT/bin/fuzz_target"
  # AFL runs the real binary, not the shell wrapper: the forkserver handshake
  # does not survive the extra exec layer, which showed up as zero executions.
  printf 'ddjvu -format=ppm @@ /dev/null\n' > "$OUT/cmd"
  echo afl > "$OUT/engine"
}

jbig2dec_build() {
  cd "$WORK"
  if [ ! -d jbig2dec-0.20 ]; then
    curl -fsSL -o jbig2dec.tar.gz \
      "https://github.com/ArtifexSoftware/jbig2dec/releases/download/0.20/jbig2dec-0.20.tar.gz"
    tar xzf jbig2dec.tar.gz
  fi
  cd jbig2dec-0.20
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  if [ ! -f Makefile ]; then
    ./configure --disable-shared > "$OUT/logs/configure.log" 2>&1 || { cat "$OUT/logs/configure.log"; exit 1; }
  fi
  make -j"$(nproc)" > "$OUT/logs/build.log" 2>&1 || { cat "$OUT/logs/build.log"; exit 1; }
  cat > "$OUT/jbig2_fuzzer.c" <<'C'
#include <stdint.h>
#include <stddef.h>
#include <jbig2.h>
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    Jbig2Ctx *ctx = jbig2_ctx_new(NULL, JBIG2_OPTIONS_EMBEDDED, NULL, NULL, NULL);
    if (!ctx) return 0;
    jbig2_data_in(ctx, data, size);
    (void)jbig2_complete_page(ctx);
    jbig2_ctx_free(ctx);
    return 0;
}
C
  lib=$(ls .libs/libjbig2dec.a libjbig2dec.a 2>/dev/null | head -1 || true)
  if [ -z "${lib:-}" ]; then
    echo "::error::jbig2dec produced no static library; make did not finish. See out/logs/build.log."
    exit 1
  fi
  clang -O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer -I. \
    -o "$OUT/bin/fuzz_target" "$OUT/jbig2_fuzzer.c" "$lib" 2> "$OUT/logs/harness.log"
  echo libfuzzer > "$OUT/engine"
  echo 10 > "$OUT/fuzz_timeout"
}

libtiff_common() {
  cd "$WORK"
  [ -d libtiff ] || git clone --depth 1 --branch v4.7.2 https://gitlab.com/libtiff/libtiff.git
  cd libtiff
}

libtiff_tiffcrop_build() {
  libtiff_common
  export CC=afl-clang-fast CXX=afl-clang-fast++
  export CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address"
  export CXXFLAGS="$CFLAGS" LDFLAGS="-fsanitize=address"
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_FLAGS="$CFLAGS" -DCMAKE_CXX_FLAGS="$CXXFLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=address" \
    -DBUILD_SHARED_LIBS=OFF -Dtiff-tools=ON -Dtiff-tests=OFF > "$OUT/logs/cmake.log" 2>&1
  cmake --build build -j"$(nproc)" > "$OUT/logs/build.log" 2>&1
  cp build/tools/tiffcrop "$OUT/bin/tiffcrop"
  # tiffcrop takes source then output. The old wrapper passed -E before the
  # input, so the tool took the input as the option value and never opened the
  # fuzzed file - eight instrumented edges, which is argument parsing only.
  printf '#!/bin/sh\no=$(mktemp)\nexec "$(dirname "$0")/tiffcrop" "$1" "$o"\n' > "$OUT/bin/fuzz_target"
  chmod +x "$OUT/bin/fuzz_target"
  printf 'tiffcrop @@ /tmp/tiffcrop-out.tif\n' > "$OUT/cmd"
  echo afl > "$OUT/engine"
}

libtiff_pixarlog_build() {
  libtiff_common
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  cmake -S . -B build-fuzz -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_FLAGS="$CFLAGS" -DBUILD_SHARED_LIBS=OFF -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=address" \
    -Dtiff-tools=OFF -Dtiff-tests=OFF > "$OUT/logs/cmake.log" 2>&1 || { cat "$OUT/logs/cmake.log"; exit 1; }
  cmake --build build-fuzz -j"$(nproc)" > "$OUT/logs/build.log" 2>&1 || { cat "$OUT/logs/build.log"; exit 1; }
  cat > "$OUT/tiff_fuzzer.c" <<'C'
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <tiffio.h>
typedef struct { const uint8_t *d; size_t n, off; } Mem;
static tmsize_t rd(thandle_t h, void *b, tmsize_t n) {
    Mem *m = (Mem *)h; if (m->off >= m->n) return 0;
    tmsize_t a = (tmsize_t)(m->n - m->off); if (n > a) n = a;
    memcpy(b, m->d + m->off, (size_t)n); m->off += (size_t)n; return n; }
static tmsize_t wr(thandle_t h, void *b, tmsize_t n) { (void)h;(void)b; return n; }
static toff_t sk(thandle_t h, toff_t o, int w) {
    Mem *m = (Mem *)h; size_t p = (w==SEEK_SET)?(size_t)o:(w==SEEK_CUR)?m->off+(size_t)o:(size_t)m->n+(size_t)o;
    if (p > m->n) return (toff_t)-1; m->off = p; return (toff_t)p; }
static int cl(thandle_t h) { (void)h; return 0; }
static toff_t sz(thandle_t h) { return (toff_t)((Mem *)h)->n; }
static int mp(thandle_t h, void **b, toff_t *s) { (void)h;(void)b;(void)s; return 0; }
static void um(thandle_t h, void *b, toff_t s) { (void)h;(void)b;(void)s; }
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 8) return 0;
    Mem m = { data, size, 0 };
    TIFF *t = TIFFClientOpen("m", "r", (thandle_t)&m, rd, wr, sk, cl, sz, mp, um);
    if (!t) return 0;
    uint32_t w = 0, h = 0;
    TIFFGetField(t, TIFFTAG_IMAGEWIDTH, &w);
    TIFFGetField(t, TIFFTAG_IMAGELENGTH, &h);
    if (w && h && w < 8192 && h < 8192) {
        uint32_t *r = (uint32_t *)_TIFFmalloc((tmsize_t)w * h * sizeof(uint32_t));
        if (r) { TIFFReadRGBAImageOriented(t, w, h, r, ORIENTATION_TOPLEFT, 0); _TIFFfree(r); }
    }
    TIFFClose(t); return 0;
}
C
  clang -O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer -Ilibtiff -Ibuild-fuzz/libtiff \
    -o "$OUT/bin/fuzz_target" "$OUT/tiff_fuzzer.c" build-fuzz/libtiff/libtiff.a \
    -lz -ljpeg -lzstd -llzma -lwebp -lLerc 2> "$OUT/logs/harness.log" || \
  clang -O1 -g -fsanitize=address,fuzzer -Ilibtiff -o "$OUT/bin/fuzz_target" "$OUT/tiff_fuzzer.c" \
    build-fuzz/libtiff/libtiff.a -lz -ljpeg 2>&1 | tee -a "$OUT/logs/harness.log"
  echo libfuzzer > "$OUT/engine"
}

emit_assets() {
  # Write the harness source and dictionaries the two added targets need.
  mkdir -p "$OUT/assets"
  cat > "$OUT/assets/ft_fuzz.cc" <<'FT_EOF'
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_GLYPH_H
#include FT_MODULE_H
#include FT_SYNTHESIS_H
#include FT_TRUETYPE_TABLES_H
#include FT_ADVANCES_H
#include FT_MULTIPLE_MASTERS_H

static void load_all(FT_Face face) {
  if (face->num_glyphs <= 0) return;
  long n = face->num_glyphs;
  if (n > 600) n = 600;
  FT_Int32 modes[3] = {FT_LOAD_DEFAULT,
                       FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP,
                       FT_LOAD_FORCE_AUTOHINT};
  for (long g = 0; g < n; g++) {
    for (int m = 0; m < 3; m++) {
      if (FT_Load_Glyph(face, (FT_UInt)g, modes[m]) == 0) {
        if (face->glyph->format != FT_GLYPH_FORMAT_BITMAP)
          FT_Render_Glyph(face->glyph, FT_RENDER_MODE_NORMAL);
        FT_Load_Glyph(face, (FT_UInt)g, modes[m] | FT_LOAD_NO_SCALE);
      }
    }
    if (face->face_flags & FT_FACE_FLAG_SCALABLE) {
      FT_Fixed adv = 0;
      FT_Get_Advance(face, (FT_UInt)g, FT_LOAD_DEFAULT, &adv);
    }
  }
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  if (size < 8 || size > (1u << 20)) return 0;
  FT_Library lib = NULL;
  if (FT_Init_FreeType(&lib)) return 0;

  for (int iv = 35; iv <= 40; iv += 5) {
    FT_UInt v = (FT_UInt)iv;
    FT_Property_Set(lib, "truetype", "interpreter-version", &v);
    FT_Face probe = NULL;
  if (FT_New_Memory_Face(lib, data, (FT_Long)size, -1, &probe) == 0) {
    long nfaces = probe->num_faces;
    FT_Done_Face(probe);
    if (nfaces < 1) nfaces = 1;
    if (nfaces > 4) nfaces = 4;
    for (long fi = 0; fi < nfaces; fi++) {
      FT_Face face = NULL;
      if (FT_New_Memory_Face(lib, data, (FT_Long)size, fi, &face)) continue;
      if (FT_IS_SCALABLE(face))
        FT_Set_Char_Size(face, 0, 20 * 64, 72, 72);
      else
        FT_Set_Pixel_Sizes(face, 16, 16);
      if (face->face_flags & FT_FACE_FLAG_MULTIPLE_MASTERS) {
        FT_MM_Var *mm = NULL;
        if (FT_Get_MM_Var(face, &mm) == 0) {
          if (mm->num_axis > 0 && mm->num_axis <= 32) {
            FT_Fixed *coords = (FT_Fixed *)calloc(mm->num_axis, sizeof(FT_Fixed));
            if (coords) {
              for (FT_UInt a = 0; a < mm->num_axis; a++) {
                FT_Var_Axis *ax = &mm->axis[a];
                coords[a] = ax->minimum + (ax->maximum - ax->minimum) / 3;
              }
              FT_Set_Var_Design_Coordinates(face, mm->num_axis, coords);
              free(coords);
            }
          }
          FT_Done_MM_Var(lib, mm);
        }
      }
      load_all(face);
      FT_Done_Face(face);
    }
  }
  }
  FT_Done_FreeType(lib);
  return 0;
}
FT_EOF
  cat > "$OUT/assets/archive.dict" <<'AR_EOF'
ustar="ustar"
ustar00="ustar\x0000"
cpio_odc="070707"
cpio_newc="070701"
zip="PK\x03\x04"
zip_eocd="PK\x05\x06"
rar4="Rar!\x1a\x07\x00"
rar5="Rar!\x1a\x07\x01\x00"
sevenz="7z\xbc\xaf\x27\x1c"
bzip2="BZh"
gzip="\x1f\x8b\x08"
xz="\xfd7zXZ\x00"
zstd="\x28\xb5\x2f\xfd"
lz4="\x04\x22\x4d\x18"
cab="MSCF"
xar="xar!"
ar="!<arch>\x0a"
iso9660="CD001"
lha="\x2d\x6ch\x2d"
warc="WARC/1.0"
png="\x89PNG\x0d\x0a\x1a\x0a"
AR_EOF
  cat > "$OUT/assets/sfnt.dict" <<'SF_EOF'
sfnt1="\x00\x01\x00\x00"
otto="OTTO"
true="true"
typ1="typ1"
ttcf="ttcf"
cmap="cmap"
glyf="glyf"
loca="loca"
head="head"
hhea="hhea"
hmtx="hmtx"
maxp="maxp"
cvt="cvt "
fpgm="fpgm"
prep="prep"
gasp="gasp"
kern="kern"
gdef="GDEF"
gpos="GPOS"
gsub="GSUB"
fvar="fvar"
gvar="gvar"
hvar="HVAR"
avar="avar"
mvar="MVAR"
sbix="sbix"
colr="COLR"
cpal="CPAL"
svg="SVG "
cff="CFF "
cff2="CFF2"
vorg="VORG"
vdmx="VDMX"
SF_EOF
  cat > "$OUT/assets/ljpeg_fuzz.c" <<'LJ_EOF'

#include <stdint.h>
#include <stddef.h>
#include <setjmp.h>
#include <stdlib.h>
#include <stdio.h>
#include <jpeglib.h>

struct my_err { struct jpeg_error_mgr pub; jmp_buf jb; };

static void on_error(j_common_ptr c) {
  struct my_err *e = (struct my_err *)c->err;
  longjmp(e->jb, 1);
}
static void on_msg(j_common_ptr c, int level) { (void)c; (void)level; }
static void on_output(j_common_ptr c) { (void)c; }

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  struct jpeg_decompress_struct cinfo;
  struct my_err jerr;
  unsigned char *buf = NULL;
  size_t row;
  if (size < 2 || size > (1u << 22)) return 0;
  cinfo.err = jpeg_std_error(&jerr.pub);
  jerr.pub.error_exit = on_error;
  jerr.pub.emit_message = on_msg;
  jerr.pub.output_message = on_output;
  if (setjmp(jerr.jb)) {
    jpeg_destroy_decompress(&cinfo);
    free(buf);
    return 0;
  }
  jpeg_create_decompress(&cinfo);
  jpeg_mem_src(&cinfo, (unsigned char *)data, (unsigned long)size);
  (void)jpeg_read_header(&cinfo, TRUE);
  cinfo.out_color_space = JCS_RGB;
  (void)jpeg_start_decompress(&cinfo);
  row = (size_t)cinfo.output_width * (size_t)cinfo.output_components;
  if (row == 0 || row > (1u << 22)) {
    jpeg_destroy_decompress(&cinfo);
    return 0;
  }
  buf = (unsigned char *)malloc(row);
  if (buf) {
    while (cinfo.output_scanline < cinfo.output_height) {
      JSAMPROW p = buf;
      if (jpeg_read_scanlines(&cinfo, &p, 1) == 0) break;
    }
  }
  (void)jpeg_finish_decompress(&cinfo);
  jpeg_destroy_decompress(&cinfo);
  free(buf);
  return 0;
}
LJ_EOF
  cat > "$OUT/assets/zlib_fuzz.c" <<'ZL_EOF'
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>
#include <zlib.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  if (size < 2 || size > (1u << 20)) return 0;
  uLongf out_len = 1u << 20;
  unsigned char *out = (unsigned char *)malloc(out_len);
  if (!out) return 0;
  (void)uncompress(out, &out_len, data, (uLong)size);
  z_stream s;
  memset(&s, 0, sizeof s);
  if (inflateInit2(&s, -15) == Z_OK) {
    unsigned char sink[8192];
    int rc, guard = 0;
    s.next_in = (Bytef *)data;
    s.avail_in = (uInt)size;
    do {
      s.next_out = sink;
      s.avail_out = (uInt)sizeof sink;
      rc = inflate(&s, Z_NO_FLUSH);
    } while (rc == Z_OK && ++guard < 4096);
    inflateEnd(&s);
  }
  free(out);
  return 0;
}
ZL_EOF
  cat > "$OUT/assets/gif_fuzz.c" <<'GF_EOF'
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>
#include <gif_lib.h>

typedef struct { const uint8_t *p; size_t n; size_t off; } memsrc;

static int read_mem(GifFileType *g, GifByteType *buf, int len) {
  memsrc *m = (memsrc *)g->UserData;
  size_t k;
  if (!m || m->off >= m->n) return 0;
  k = m->n - m->off;
  if ((size_t)len < k) k = (size_t)len;
  memcpy(buf, m->p + m->off, k);
  m->off += k;
  return (int)k;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  memsrc m;
  int err = 0;
  GifFileType *g;
  if (size < 6 || size > (1u << 20)) return 0;
  m.p = data; m.n = size; m.off = 0;
  g = DGifOpen(&m, read_mem, &err);
  if (!g) return 0;
  (void)DGifSlurp(g);
  DGifCloseFile(g, &err);
  return 0;
}
GF_EOF
}

fetch_pinned() {
  # fetch_pinned <dir> <url> <sha>
  local dir="$1" url="$2" sha="$3"
  if [ ! -d "$dir/.git" ]; then
    mkdir -p "$dir" && cd "$dir"
    git init -q .
    git remote add origin "$url"
    git fetch -q --depth 1 origin "$sha" 2>/dev/null || git fetch -q origin "$sha" 2>/dev/null || git fetch -q origin
    git checkout -q "$sha" 2>/dev/null || { echo "::error::cannot check out pinned $dir at $sha"; exit 1; }
    cd - >/dev/null
  fi
}

libjpeg_turbo_build() {
  cd "$WORK"
  fetch_pinned libjpeg_turbo https://github.com/libjpeg-turbo/libjpeg-turbo.git 1c00544ba99ec151c3f4aa3c93c099f9079950cc
  cd libjpeg_turbo
  echo "::notice::libjpeg-turbo pinned at $(git rev-parse --short HEAD)"
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=OFF -DWITH_JAVA=OFF -DWITH_SIMD=OFF -DWITH_12BIT=OFF \
    -DCMAKE_C_FLAGS="$CFLAGS" > "$OUT/logs/cmake.log" 2>&1 \
    || { echo "::error::libjpeg-turbo configure failed: $(tail -n 3 "$OUT/logs/cmake.log" | tr '\n' ' ' | head -c 250)"; exit 1; }
  cmake --build build -j"$(nproc)" --target jpeg-static > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::libjpeg-turbo build failed: $(grep -m1 -o 'error:.*' "$OUT/logs/build.log" | head -c 200)"; exit 1; }
  lib=$(find build -name 'libjpeg*.a' 2>/dev/null | head -1 || true)
  [ -n "${lib:-}" ] || { echo "::error::libjpeg-turbo produced no static archive"; exit 1; }
  emit_assets
  clang -O1 -g -fsanitize=address,fuzzer -fno-omit-frame-pointer -I. -Ibuild \
    "$OUT/assets/ljpeg_fuzz.c" -o "$OUT/bin/fuzz_target" "$lib" 2> "$OUT/logs/harness.log" \
    || { echo "::error::libjpeg-turbo harness failed: $(head -3 "$OUT/logs/harness.log" | tr '\n' ' ' | head -c 300)"; exit 1; }
  echo libfuzzer > "$OUT/engine"
  echo 10 > "$OUT/fuzz_timeout"
}

zlib_build() {
  cd "$WORK"
  fetch_pinned zlib https://github.com/madler/zlib.git 99623ef7097352da7993ba614161fd6a311e046e
  cd zlib
  echo "::notice::zlib pinned at $(git rev-parse --short HEAD)"
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_C_FLAGS="$CFLAGS" > "$OUT/logs/cmake.log" 2>&1 \
    || { echo "::error::zlib configure failed: $(tail -n 3 "$OUT/logs/cmake.log" | tr '\n' ' ' | head -c 250)"; exit 1; }
  cmake --build build -j"$(nproc)" --target zlibstatic > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::zlib build failed: $(grep -m1 -o 'error:.*' "$OUT/logs/build.log" | head -c 200)"; exit 1; }
  lib=$(find build -name 'libz*.a' 2>/dev/null | head -1 || true)
  [ -n "${lib:-}" ] || { echo "::error::zlib produced no static archive"; exit 1; }
  emit_assets
  clang -O1 -g -fsanitize=address,fuzzer -fno-omit-frame-pointer -I. -Ibuild \
    "$OUT/assets/zlib_fuzz.c" -o "$OUT/bin/fuzz_target" "$lib" 2> "$OUT/logs/harness.log" \
    || { echo "::error::zlib harness failed: $(head -3 "$OUT/logs/harness.log" | tr '\n' ' ' | head -c 300)"; exit 1; }
  echo libfuzzer > "$OUT/engine"
}

libgif_build() {
  cd "$WORK"
  fetch_pinned libgif https://git.code.sf.net/p/giflib/code 98ec5f7e079d52271ce2379def15f68c10d7a695
  cd libgif
  echo "::notice::libgif pinned at $(git rev-parse --short HEAD)"
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  clang $CFLAGS -I. -c dgif_lib.c gifalloc.c gif_font.c gif_hash.c gif_err.c openbsd-reallocarray.c \
    > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::libgif build failed: $(grep -m1 -o 'error:.*' "$OUT/logs/build.log" | head -c 200)"; exit 1; }
  ar rcs libgif.a dgif_lib.o gifalloc.o gif_font.o gif_hash.o gif_err.o openbsd-reallocarray.o
  emit_assets
  clang -O1 -g -fsanitize=address,fuzzer -fno-omit-frame-pointer -I. \
    "$OUT/assets/gif_fuzz.c" -o "$OUT/bin/fuzz_target" libgif.a 2> "$OUT/logs/harness.log" \
    || { echo "::error::libgif harness failed: $(head -3 "$OUT/logs/harness.log" | tr '\n' ' ' | head -c 300)"; exit 1; }
  echo libfuzzer > "$OUT/engine"
}

poppler_build() {
  cd "$WORK"
  fetch_pinned poppler https://gitlab.freedesktop.org/poppler/poppler.git 68d8cab99a4445b8064c406fef16457b79f1e4ff
  cd poppler
  echo "::notice::poppler pinned at $(git rev-parse --short HEAD)"
  export CC=afl-clang-fast CXX=afl-clang-fast++
  export CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address"
  export CXXFLAGS="$CFLAGS" LDFLAGS="-fsanitize=address"
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_UTILS=ON -DENABLE_CPP=OFF -DENABLE_GLIB=OFF -DENABLE_GOBJECT_INTROSPECTION=OFF \
    -DENABLE_QT5=OFF -DENABLE_QT6=OFF -DENABLE_LIBTIFF=OFF -DENABLE_LIBCURL=OFF \
    -DENABLE_NSS3=OFF -DENABLE_GPGME=OFF -DENABLE_HARFBUZZ=OFF -DENABLE_BROTLI=OFF \
    -DENABLE_BOOST=OFF -DENABLE_LCMS=OFF -DFONT_CONFIGURATION=generic \
    -DENABLE_LIBPNG=ON -DENABLE_LIBJPEG=ON -DENABLE_ZLIB=ON -DENABLE_SPLASH=ON \
    -DCMAKE_C_FLAGS="$CFLAGS" -DCMAKE_CXX_FLAGS="$CFLAGS" > "$OUT/logs/cmake.log" 2>&1 \
    || { echo "::error::poppler configure failed"; tail -n 15 "$OUT/logs/cmake.log" | sed 's/^/::error::/'; exit 1; }
  cmake --build build -j"$(nproc)" --target pdftotext > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::poppler build failed"; grep -o "error: [^\"]*" "$OUT/logs/build.log" | head -8 | sed 's/^/::error::/'; tail -n 10 "$OUT/logs/build.log" | sed 's/^/::error::/'; exit 1; }
  cp build/utils/pdftotext "$OUT/bin/pdftotext"
  printf 'pdftotext -q @@ /dev/null\n' > "$OUT/cmd"
  echo afl > "$OUT/engine"
}

libarchive_build() {
  cd "$WORK"
  fetch_pinned libarchive https://github.com/libarchive/libarchive.git 2d3a853910193791ca11e71784542603e17f4924
  cd libarchive
  echo "::notice::libarchive pinned at $(git rev-parse --short HEAD)"
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DENABLE_OPENSSL=OFF -DENABLE_LIBXML2=OFF \
    -DENABLE_EXPAT=OFF -DENABLE_ZLIB=ON -DENABLE_BZip2=ON -DENABLE_LZMA=ON \
    -DENABLE_ZSTD=ON -DENABLE_LZ4=ON -DENABLE_ACL=OFF -DENABLE_XATTR=OFF \
    -DENABLE_TEST=OFF -DENABLE_TAR=OFF -DENABLE_CPIO=OFF -DENABLE_CAT=OFF \
    -DENABLE_INSTALL=OFF -DCMAKE_C_FLAGS="$CFLAGS" > "$OUT/logs/cmake.log" 2>&1 \
    || { echo "::error::libarchive configure failed"; tail -n 15 "$OUT/logs/cmake.log" | sed 's/^/::error::/'; exit 1; }
  cmake --build build -j"$(nproc)" > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::libarchive build failed: $(grep -m1 -o 'error:.*' "$OUT/logs/build.log" | head -c 200)"; exit 1; }
  lib=$(find build -name 'libarchive*.a' 2>/dev/null | head -1 || true)
  if [ -z "${lib:-}" ]; then
    echo "::error::libarchive built nothing static; ENABLE_STATIC=ON did not produce an archive"
    exit 1
  fi
  echo "::notice::libarchive static archive $lib"
  libs=""
  for l in z bz2 lzma zstd lz4; do
    for d in /usr/lib/x86_64-linux-gnu /usr/lib /usr/lib64 /lib/x86_64-linux-gnu; do
      if [ -e "$d/lib$l.so" ]; then libs="$libs -l$l"; break; fi
    done
  done
  echo "::notice::libarchive link libs:$libs"
  clang++ -O1 -g -fsanitize=address,fuzzer -fno-omit-frame-pointer \
    -Icontrib/oss-fuzz -Ilibarchive contrib/oss-fuzz/libarchive_fuzzer.cc \
    -o "$OUT/bin/fuzz_target" "$lib" $libs \
    2> "$OUT/logs/harness.log" \
    || { echo "::error::libarchive harness link failed: $(head -3 "$OUT/logs/harness.log" | tr '\n' ' ' | head -c 300)"; exit 1; }
  emit_assets; cp "$OUT/assets/archive.dict" "$OUT/dict"
  echo libfuzzer > "$OUT/engine"
}

freetype_build() {
  cd "$WORK"
  fetch_pinned freetype https://gitlab.freedesktop.org/freetype/freetype.git 84255ea20269cfc0f92fd15cdfcd8afa1e7e9c8c
  cd freetype
  echo "::notice::freetype pinned at $(git rev-parse --short HEAD)"
  export CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo -DBUILD_SHARED_LIBS=OFF \
    -DFT_DISABLE_BZIP2=TRUE -DFT_DISABLE_BROTLI=TRUE -DFT_DISABLE_HARFBUZZ=TRUE \
    -DFT_DISABLE_PNG=TRUE -DCMAKE_C_FLAGS="$CFLAGS" > "$OUT/logs/cmake.log" 2>&1 \
    || { echo "::error::freetype configure failed"; tail -n 15 "$OUT/logs/cmake.log" | sed 's/^/::error::/'; exit 1; }
  cmake --build build -j"$(nproc)" --target freetype > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::freetype build failed"; tail -n 15 "$OUT/logs/build.log" | sed 's/^/::error::/'; exit 1; }
  emit_assets; cp "$OUT/assets/ft_fuzz.cc" "$OUT/ft_fuzz.cc"
  clang++ -O1 -g -fsanitize=address,fuzzer -fno-omit-frame-pointer -Iinclude \
    "$OUT/ft_fuzz.cc" -o "$OUT/bin/fuzz_target" build/libfreetype.a -lz \
    2> "$OUT/logs/harness.log" \
    || { echo "::error::freetype harness link failed"; grep -o "undefined reference to [^ ]*" "$OUT/logs/harness.log" | head -5 | sed 's/^/::error::/'; tail -n 10 "$OUT/logs/harness.log" | sed 's/^/::error::/'; exit 1; }
  emit_assets; cp "$OUT/assets/sfnt.dict" "$OUT/dict"
  echo libfuzzer > "$OUT/engine"
}

libheif_box_build() {
  cd "$WORK"
  [ -d libheif ] || git clone --depth 1 --branch v1.23.7 https://github.com/strukturag/libheif.git
  cd libheif
  export CC=clang CXX=clang++
  export CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer-no-link"
  export CXXFLAGS="$CFLAGS"
  cmake -S . -B build-fuzz -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_FLAGS="$CFLAGS" -DCMAKE_CXX_FLAGS="$CXXFLAGS" -DBUILD_SHARED_LIBS=OFF \
    -DWITH_EXAMPLES=ON -DWITH_LIBDE265=OFF -DWITH_X265=OFF -DWITH_AOM_DECODER=OFF \
    -DWITH_AOM_ENCODER=OFF -DWITH_DAV1D=OFF -DWITH_RAV1E=OFF \
    -DWITH_JPEG_DECODER=OFF -DWITH_JPEG_ENCODER=OFF \
    -DWITH_EXAMPLES=OFF -DBUILD_TESTING=OFF \
    -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=address" > "$OUT/logs/cmake.log" 2>&1 \
    || { echo "::error::libheif configure failed"; tail -n 15 "$OUT/logs/cmake.log" | sed 's/^/::error::/'; exit 1; }
  cmake --build build-fuzz -j"$(nproc)" > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::libheif build failed"; tail -n 15 "$OUT/logs/build.log" | sed 's/^/::error::/'; exit 1; }
  cat > "$OUT/heif_fuzzer.cc" <<'CXX'
#include <cstdint>
#include <cstddef>
#include <libheif/heif.h>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 8) return 0;
    heif_context *ctx = heif_context_alloc();
    if (!ctx) return 0;
    (void)heif_context_read_from_memory_without_copy(ctx, data, size, nullptr);
    (void)heif_context_get_number_of_top_level_images(ctx);
    heif_context_free(ctx);
    return 0;
}
CXX
  echo "::notice::libheif stage=configure done"
  echo "::notice::libheif stage=build done"
  # libheif keeps its public headers in libheif/api/libheif, not libheif/.
  # SharpYuvConvert comes from libwebp sharpyuv, which libheif links when it finds it.
  # heif_version.h is generated into the build tree and its location depends on
  # the cmake layout, so find it and derive the include root instead of guessing.
  vh=$(find build-fuzz -name heif_version.h 2>/dev/null | head -1 || true)
  vinc=""
  if [ -n "${vh:-}" ]; then vinc="-I$(dirname "$(dirname "$vh")")"; fi
  echo "::notice::libheif version header at ${vh:-NOT FOUND} include=${vinc:-none}"
  clang++ -O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer \
    -Ilibheif/api $vinc \
    -o "$OUT/bin/fuzz_target" "$OUT/heif_fuzzer.cc" build-fuzz/libheif/libheif.a \
    -ldl -lpthread -lm -lsharpyuv -lwebp 2> "$OUT/logs/harness.log" \
    || { echo "::error::libheif harness link failed; first undefined symbols:"
         grep -o "undefined reference to [^ ]*" "$OUT/logs/harness.log" | head -5 | sed 's/^/::error::/' || true
         tail -n 10 "$OUT/logs/harness.log" | sed 's/^/::error::/'; exit 1; }
  echo "::notice::libheif stage=harness done"
  echo libfuzzer > "$OUT/engine"
}


ncompress_build() {
  # Resolve the harness path before any cd: the script is invoked by a relative
  # path from the repo root, so $(dirname "$0") only works from there.
  here=$(cd "$(dirname "$0")" && pwd)
  cd "$WORK"
  fetch_pinned ncompress https://github.com/vapier/ncompress.git 03592d7a4702bb83558b6f1520c2a6a5381374c8
  cd ncompress
  # The CLI is built only to make seed streams; the fuzzed target is the
  # decoder called directly, because the CLI tops out at 85 edges.
  make clean > /dev/null 2>&1 || true
  make CC=clang CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address" \
       LDFLAGS="-fsanitize=address" > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::ncompress CLI build failed: $(tail -n 3 "$OUT/logs/build.log" | tr '\n' ' ' | head -c 250)"; exit 1; }
  [ -x compress ] || { echo "::error::ncompress produced no compress binary"; exit 1; }
  harness="$here/ncompress_fuzz.c"
  [ -f "$harness" ] || { echo "::error::ncompress harness source missing at $harness"; exit 1; }
  clang -O1 -g -fno-omit-frame-pointer -fsanitize=address,fuzzer \
    -DUTIME_H -DLSTAT -DUSERMEM=800000 -I. \
    "$harness" -o "$OUT/bin/fuzz_target" 2> "$OUT/logs/harness.log" \
    || { echo "::error::ncompress harness failed: $(tail -n 3 "$OUT/logs/harness.log" | tr '\n' ' ' | head -c 300)"; exit 1; }
  echo "::notice::ncompress built at $(git rev-parse --short HEAD 2>/dev/null || echo unknown), decoder harness linked"
  echo libfuzzer > "$OUT/engine"
  echo 10 > "$OUT/fuzz_timeout"
}

cpio_build() {
  cd "$WORK"
  if [ ! -d cpio-2.15 ]; then
    curl -fsSL -o cpio.tar.gz "https://ftp.gnu.org/gnu/cpio/cpio-2.15.tar.gz" \
      || { echo "::error::cpio download failed"; exit 1; }
    tar xzf cpio.tar.gz || { echo "::error::cpio unpack failed"; exit 1; }
  fi
  cd cpio-2.15
  export CC=afl-clang-fast
  export CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address"
  export LDFLAGS="-fsanitize=address"
  if [ ! -f Makefile ]; then
    ./configure --disable-nls > "$OUT/logs/configure.log" 2>&1 \
      || { echo "::error::cpio configure failed: $(tail -n 3 "$OUT/logs/configure.log" | tr '\n' ' ' | head -c 250)"; exit 1; }
  fi
  make -j"$(nproc)" > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::cpio build failed: $(grep -m1 -o 'error:.*' "$OUT/logs/build.log" | head -c 200)"; exit 1; }
  [ -x src/cpio ] || { echo "::error::cpio produced no binary"; exit 1; }
  cp src/cpio "$OUT/bin/cpio"
  echo "::notice::cpio 2.15 built"
  echo afl > "$OUT/engine"
  # Extraction, not listing: the file-creation, hardlink, symlink and device
  # paths are where an archive parser breaks, and -t never reaches them. The
  # target dir is a small tmpfs so a fuzz run cannot fill the runner's disk.
  mkdir -p "$OUT/extract"
  if sudo -n mount -t tmpfs -o size=128m tmpfs "$OUT/extract" 2>/dev/null; then
    echo "::notice::cpio extract dir is a 128m tmpfs"
  else
    echo "::notice::cpio extract dir is on disk (tmpfs mount unavailable)"
  fi
  echo "cpio -idm --no-absolute-filenames --quiet -D $OUT/extract -F @@" > "$OUT/cmd"
}


exim_build() {
  cd "$WORK"
  if [ ! -d exim-4.98 ]; then
    # ftp.exim.org moves release tarballs into old/ once a newer one ships, so
    # try the current path and the archive path before giving up.
    got=0
    for u in \
      "https://ftp.exim.org/pub/exim/exim4/exim-4.98.tar.gz" \
      "https://ftp.exim.org/pub/exim/exim4/old/exim-4.98.tar.gz" \
      "https://downloads.exim.org/exim4/old/exim-4.98.tar.gz"; do
      if curl -fsSL -o exim.tar.gz "$u"; then got=1; echo "::notice::exim tarball from $u"; break; fi
    done
    [ "$got" -eq 1 ] || { echo "::error::exim download failed from every known path"; exit 1; }
    tar xzf exim.tar.gz || { echo "::error::exim unpack failed"; exit 1; }
  fi
  cd exim-4.98
  mkdir -p Local "$OUT/etc" "$WORK/spool" "$WORK/logs"
  python3 - "$OUT" "$WORK" <<'PY'
import sys
out, work = sys.argv[1], sys.argv[2]
res = []
for l in open('src/EDITME').read().splitlines():
    if l.startswith('BIN_DIRECTORY='):
        res.append('BIN_DIRECTORY=%s/bin' % out)
    elif l.startswith('SPOOL_DIRECTORY='):
        res.append('SPOOL_DIRECTORY=%s/spool' % work)
    elif l.startswith('EXIM_USER='):
        res.append('EXIM_USER=')
    else:
        res.append(l)
res += ['LOG_FILE_PATH=%s/logs/%%slog' % work,
        'EXIM_GROUP=',
        'CONFIGURE_FILE=%s/etc/exim.conf' % out,
        'CFLAGS += -O1 -g -fno-omit-frame-pointer -fsanitize=address',
        # Exim links with $(LFLAGS), not LDFLAGS; without this the objects
        # reference __asan_* and the link dies.
        'LFLAGS += -fsanitize=address',
        'LDFLAGS += -fsanitize=address']
open('Local/Makefile', 'w').write('\n'.join(res) + '\n')
PY
  # buildconfig reads CONFIGURE_FILE at build time, so the config has to exist
  # before make runs, not after.
  # A config that accepts everything and blackholes it. acl_smtp_mime is what
  # forces the MIME structure to be parsed before DATA is accepted, which is the
  # surface that matters: boundaries, part headers, encoded words.
  cat > "$OUT/etc/exim.conf" <<'CONF'
primary_hostname = fuzz.local
acl_smtp_mail = accept
acl_smtp_rcpt = accept
acl_smtp_mime = accept
acl_smtp_data = accept
begin routers
blackhole:
  driver = redirect
  data = :blackhole:
CONF
  make -j"$(nproc)" > "$OUT/logs/build.log" 2>&1 \
    || { echo "::error::exim build failed: $(grep -m1 -o 'error:.*' "$OUT/logs/build.log" | head -c 200) $(tail -n 6 "$OUT/logs/build.log" | tr '\n' ' ' | head -c 400)"; exit 1; }
  eximbin=$(find build-* -maxdepth 1 -name exim -type f 2>/dev/null | head -1)
  [ -n "${eximbin:-}" ] || { echo "::error::exim produced no binary"; exit 1; }
  cp "$eximbin" "$OUT/bin/exim"
  printf '#!/bin/sh\nexec "$(dirname "$0")/exim" -bS -oP "$(dirname "$0")/../spool/pid" < "$1"\n' > "$OUT/bin/exim_run"
  chmod +x "$OUT/bin/exim_run"
  echo "::notice::exim 4.98 built, batch-SMTP wrapper in place"
  echo afl > "$OUT/engine"
  echo 'exim_run @@' > "$OUT/cmd"
}

case "$MODE" in
  build)
    case "$TARGET" in
      djvulibre_mmr) djvulibre_build ;;
      jbig2dec) jbig2dec_build ;;
      libtiff_tiffcrop) libtiff_tiffcrop_build ;;
      libtiff_pixarlog) libtiff_pixarlog_build ;;
      libheif_box) libheif_box_build ;;
      poppler) poppler_build ;;
      libjpeg_turbo) libjpeg_turbo_build ;;
      zlib) zlib_build ;;
      libgif) libgif_build ;;
      libarchive) libarchive_build ;;
      freetype) freetype_build ;;
      ncompress) ncompress_build ;;
      cpio) cpio_build ;;
      exim) exim_build ;;
      *) echo "unknown target $TARGET"; exit 1 ;;
    esac
    ;;
  prune)
    # Drop carried inputs that take too long to replay, so a window is spent
    # exploring rather than replaying them. Numbers only in the output.
    # libFuzzer targets read the file as an argument; AFL CLI targets use @@.
    outdir="$OUT"
    bin=""; cmdargs=()
    if [ -x "$outdir/bin/fuzz_target" ]; then
      bin="$outdir/bin/fuzz_target"
    elif [ -s "$outdir/cmd" ]; then
      read -r -a cmdline < "$outdir/cmd" || true
      if [ "${#cmdline[@]}" -gt 0 ]; then
        bin="$outdir/bin/${cmdline[0]}"
        cmdargs=("${cmdline[@]:1}")
      fi
    fi
    if [ -z "$bin" ] || [ ! -x "$bin" ]; then
      echo "::notice::corpus prune skipped: no runnable target binary"
      exit 0
    fi
    total=0; dropped=0; start=$(date +%s)
    for f in "$outdir"/corpus/*; do
      [ -f "$f" ] || continue
      total=$((total + 1))
      argv=()
      for a in "${cmdargs[@]}"; do
        if [ "$a" = "@@" ]; then argv+=("$f"); else argv+=("$a"); fi
      done
      rc=0
      if [ "${#argv[@]}" -gt 0 ]; then
        timeout 2 "$bin" "${argv[@]}" >/dev/null 2>&1 || rc=$?
      else
        timeout 2 "$bin" "$f" >/dev/null 2>&1 || rc=$?
      fi
      if [ "$rc" -eq 124 ]; then rm -f "$f"; dropped=$((dropped + 1)); fi
      now=$(date +%s)
      if [ $((now - start)) -gt 240 ]; then break; fi
    done
    echo "::notice::corpus prune: $total seen, $dropped dropped as slow"
    ;;
  seed)
    case "$TARGET" in
      ncompress)
        # Seeds come from the target's own compressor, so every one is a valid
        # LZW stream and the gate measures the decoder rather than a parse error.
        n=0
        i=0
        cli="$WORK/ncompress/compress"
        for f in "$WORK/ncompress/compress.c" "$WORK/ncompress/LZW.INFO" "$WORK/ncompress/README.md"; do
          [ -f "$f" ] || continue
          i=$((i + 1))
          "$cli" -c "$f" > "$OUT/corpus/seed-$i.Z" 2>/dev/null && n=$((n + 1)) || true
        done
        seq 1 4000 > /tmp/nc-long.txt 2>/dev/null || true
        "$cli" -c /tmp/nc-long.txt > "$OUT/corpus/seed-long.Z" 2>/dev/null && n=$((n + 1)) || true
        printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' > /tmp/nc-rep.txt
        "$cli" -c /tmp/nc-rep.txt > "$OUT/corpus/seed-rep.Z" 2>/dev/null && n=$((n + 1)) || true
        echo "::notice::ncompress seeds written: $n"
        ;;
      exim)
        n=0
        for body in plain mime; do
          f="$OUT/corpus/seed-$body.smtp"
          {
            printf 'EHLO fuzz.local\nMAIL FROM:<a@example.com>\nRCPT TO:<b@example.com>\nDATA\n'
            printf 'From: a@example.com\nTo: b@example.com\nSubject: seed\n'
            if [ "$body" = mime ]; then
              printf 'MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary="b1"\n\n'
              printf -- '--b1\nContent-Type: text/plain\n\nhello\n'
              printf -- '--b1\nContent-Type: application/octet-stream\nContent-Transfer-Encoding: base64\n\naGVsbG8=\n'
              printf -- '--b1--\n'
            else
              printf '\nhello world\n'
            fi
            printf '.\nQUIT\n'
          } > "$f" 2>/dev/null && n=$((n + 1)) || true
        done
        echo "::notice::exim seeds written: $n"
        ;;
      cpio)
        # One archive per format the parser handles, made by the target itself.
        d=/tmp/cpio-seed; rm -rf "$d"; mkdir -p "$d/sub"
        printf 'alpha\n' > "$d/a.txt"
        seq 1 500 > "$d/sub/nums.txt" 2>/dev/null || true
        head -c 3000 /dev/zero > "$d/zeros.bin"
        n=0
        for fmt in newc odc bin crc; do
          ( cd "$d" && find . -type f | "$OUT/bin/cpio" -o -H "$fmt" > "$OUT/corpus/seed-$fmt.cpio" 2>/dev/null ) && n=$((n + 1)) || true
        done
        echo "::notice::cpio seeds written: $n"
        ;;
      libjpeg_turbo)
        cd "$WORK/libjpeg_turbo"
        n=0
        for f in $(find . -name '*.jpg' -size -512k 2>/dev/null | head -100 || true); do
          cp "$f" "$OUT/corpus/jpg-$(basename "$f")" 2>/dev/null && n=$((n+1)) || true
        done
        echo "::notice::libjpeg-turbo seeds written: $n"
        ;;
      zlib)
        python3 - "$OUT/corpus" <<'PY'
import os, sys, zlib
out = sys.argv[1]
samples = [b"", b"a", b"hello world" * 40, bytes(range(256)) * 8,
           b"the quick brown fox jumps over the lazy dog " * 20,
           b"\x00" * 4096, b"<xml>" + b"<item attr='v'>text</item>" * 50 + b"</xml>"]
for i, s in enumerate(samples):
    open(os.path.join(out, "seed-%02d.z" % i), "wb").write(zlib.compress(s, 9))
    co = zlib.compressobj(9, zlib.DEFLATED, -15)
    raw = co.compress(s) + co.flush()
    open(os.path.join(out, "seed-%02d.raw" % i), "wb").write(raw)
print("::notice::zlib seeds written: %d" % (2 * len(samples)))
PY
        ;;
      libgif)
        cd "$WORK/libgif"
        n=0
        for f in $(find . -name '*.gif' -size -512k 2>/dev/null | head -100 || true); do
          cp "$f" "$OUT/corpus/gif-$(basename "$f")" 2>/dev/null && n=$((n+1)) || true
        done
        echo "::notice::libgif seeds written: $n"
        ;;
      poppler)
        cd "$WORK"
        if [ ! -d poppler-test ]; then
          curl -fsSL -o poppler-test.tar.gz 'https://gitlab.freedesktop.org/poppler/test/-/archive/master/test-master.tar.gz' \
            && mkdir -p poppler-test && tar xzf poppler-test.tar.gz -C poppler-test --strip-components=1
        fi
        n=0
        for f in $(find poppler-test -name '*.pdf' -size -2M 2>/dev/null | head -200 || true); do
          cp "$f" "$OUT/corpus/pdf-$(basename "$f")" 2>/dev/null && n=$((n+1)) || true
        done
        echo "::notice::poppler seeds written: $n"
        ;;
      libarchive)
        cd "$WORK/libarchive"
        python3 - "$OUT/corpus" <<'PY'
import binascii, glob, os, sys
out = sys.argv[1]
n = 0
for path in sorted(glob.glob("libarchive/test/*.uu")):
    try:
        lines = open(path, "rb").read().splitlines()
    except OSError:
        continue
    body = []
    for line in lines:
        if line.startswith(b"begin ") or line.strip() == b"end" or not line:
            continue
        try:
            body.append(binascii.a2b_uu(line))
        except binascii.Error:
            continue
    if not body:
        continue
    name = os.path.basename(path).replace(".uu", "")
    open(os.path.join(out, name), "wb").write(b"".join(body))
    n += 1
print("::notice::libarchive seeds written: %d" % n)
PY
        ;;
      freetype)
        seeds=$(find /usr/share/fonts -type f \( -name '*.ttf' -o -name '*.otf' -o -name '*.ttc' -o -name '*.pfb' -o -name '*.pfa' \) -size -900k 2>/dev/null | head -400 || true)
        n=0
        for f in $seeds; do cp "$f" "$OUT/corpus/$(echo "$f" | tr '/' '_')" 2>/dev/null && n=$((n+1)) || true; done
        echo "::notice::freetype seeds written: $n"
        ;;
      jbig2dec)
        cd "$WORK/jbig2dec-0.20"
        seeds=$(find . \( -name '*.jb2' -o -name '*.jbig2' \) | head -300 || true)
        for f in $seeds; do cp "$f" "$OUT/corpus/$(echo "$f" | tr '/' '_')" 2>/dev/null || true; done
        [ -d test/streams ] && cp test/streams/* "$OUT/corpus/" 2>/dev/null || true ;;
      libtiff_tiffcrop|libtiff_pixarlog)
        cd "$WORK/libtiff"
        seeds=$(find test/images -name '*.tif*' | head -300 || true)
        for f in $seeds; do cp "$f" "$OUT/corpus/$(echo "$f" | tr '/' '_')" 2>/dev/null || true; done ;;
      libheif_box)
        cd "$WORK/libheif"
        seeds=$(find . \( -name '*.heic' -o -name '*.heif' -o -name '*.avif' \) | head -100 || true)
        echo "::notice::libheif seeds found: $(printf '%s' "$seeds" | grep -c . || true)"
        for f in $seeds; do cp "$f" "$OUT/corpus/$(echo "$f" | tr '/' '_')" 2>/dev/null || true; done ;;
      djvulibre_mmr)
        cd "$WORK/djvulibre-3.5.30"
        seeds=$(find . \( -name '*.djvu' -o -name '*.djv' \) | head -200 || true)
        for f in $seeds; do cp "$f" "$OUT/corpus/src_$(basename "$f")" 2>/dev/null || true; done
        mkdir -p "$WORK/seedimg"
        python3 - "$WORK/seedimg" <<'PY'
import sys, zlib, struct
out = sys.argv[1]
def chunk(t, d):
    c = t + d
    return struct.pack('>I', len(d)) + c + struct.pack('>I', zlib.crc32(c) & 0xffffffff)
for i in range(10):
    w = h = 64 + 32 * i
    rows = [b'\x00' + bytes(0 if (x // 8 + y // 8 + i) % 3 else 255 for x in range(w)) for y in range(h)]
    png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 0, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(b''.join(rows), 9)) + chunk(b'IEND', b'')
    open("%s/img%d.png" % (out, i), 'wb').write(png)
PY
        for f in "$WORK"/seedimg/*.png; do
          b=$(basename "$f" .png)
          ./tools/cjb2 -q "$f" "$OUT/corpus/cjb2_$b.djvu" 2>/dev/null || true
        done ;;
      *) echo "unknown target $TARGET"; exit 1 ;;
    esac
    if [ -f "$WORK/afl/dictionaries/tiff.dict" ] && [ "${TARGET#libtiff}" != "$TARGET" ]; then
      echo "DICT=$WORK/afl/dictionaries/tiff.dict" >> "$GITHUB_ENV"
    fi
    echo "seed files: $(find "$OUT/corpus" -type f | wc -l)"
    ;;
  gate)
    # A CLI target that parses its own arguments instead of the file shows a
    # handful of edges. Catch that before the budget is spent, not after.
    # afl-showmap on real seeds is deterministic and needs no fuzzing session,
    # so it cannot hang waiting for a forkserver that never comes up.
    engine=$(cat "$OUT/engine" 2>/dev/null || echo unknown)
    min_edges="${GATE_MIN_EDGES:-50}"
    case "$engine" in
      afl)
        map="$OUT/gate.map"; : > "$map"
        seeds=$(find "$OUT/corpus" -type f | head -5 || true)
        if [ -z "$seeds" ]; then
          echo "::error::$TARGET has an empty corpus, so the gate cannot measure anything and the run would be worthless."
          exit 3
        fi
        cmd=$(cat "$OUT/cmd" 2>/dev/null || echo "@@")
        set -- $cmd
        bin="$OUT/bin/$1"; shift
        total=0; n=0
        for f in $seeds; do
          args=""
          for a in "$@"; do [ "$a" = "@@" ] && a="$f"; args="$args $a"; done
          timeout 25 afl-showmap -q -m none -t 2000 -o "$map.one" -- "$bin" $args >/dev/null 2>&1 || true
          c=$(wc -l < "$map.one" 2>/dev/null || echo 0)
          total=$((total + c)); n=$((n + 1))
        done
        edges=$(( total / n ))
        echo "::notice::gate target=$TARGET engine=$engine seeds_measured=$n avg_edges=$edges minimum=$min_edges"
        if [ "$edges" -lt "$min_edges" ]; then
          echo "::error::$TARGET reached only $edges instrumented edges per seed across $n seeds (minimum $min_edges). The CLI invocation is probably wrong, so the budget was not spent."
          exit 3
        fi
        rm -f "$map" "$map.one" ;;
      libfuzzer)
        echo "::notice::gate target=$TARGET engine=libfuzzer skipped: the harness calls the library directly" ;;
      *)
        echo "::error::$TARGET has no engine marker; the build step did not complete"
        exit 3 ;;
    esac
    ;;
  fuzz)
    engine=$(cat "$OUT/engine")
    case "$engine" in
      afl)
        export AFL_SKIP_CPUFREQ=1 AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES=1 AFL_NO_UI=1 AFL_NO_AFFINITY=1
        # AFL++ aborts outright when ASAN_OPTIONS is set without symbolize=0.
        export ASAN_OPTIONS="abort_on_error=1:detect_leaks=0:allocator_may_return_null=1:symbolize=0"
        cmd=$(cat "$OUT/cmd" 2>/dev/null || echo "@@")
        set -- $cmd
        bin="$OUT/bin/$1"; shift
        afl-fuzz -i "$OUT/corpus" -o "$OUT/afl" -V "$BUDGET" -m none -t 2000+ \
          ${DICT:+-x "$DICT"} -- "$bin" "$@" > "$OUT/logs/afl.log" 2>&1 || true
        find "$OUT/afl" -path '*/crashes/id:*' -type f -exec cp {} "$OUT/crashes/" \; 2>/dev/null || true
        # AFL keeps what it learned in its queue, not in the seed corpus. Without
        # this the carry step ships the seeds again and every run starts over.
        qn=0
        for q in "$OUT"/afl/default/queue/id:*; do
          [ -f "$q" ] || continue
          qn_name=$(basename "$q" | tr -c 'A-Za-z0-9._-' '_')
          cp -n "$q" "$OUT/corpus/queue-$qn_name" 2>/dev/null && qn=$((qn + 1)) || true
        done
        echo "::notice::afl queue synced to corpus: $qn files, corpus now $(ls "$OUT/corpus" | wc -l)" ;;
      libfuzzer)
        export ASAN_OPTIONS="abort_on_error=1:detect_leaks=0:allocator_may_return_null=1:symbolize=1"
        # Fork mode can outlive -max_total_time when children keep restarting,
        # which is what pushed two jobs into the 355-minute wall and got them
        # cancelled with no numbers. SIGINT lets libFuzzer write its stats first.
        tmo=$((BUDGET + 180)); [ "$tmo" -lt 600 ] && tmo=600
        timeout -s INT "$tmo" "$OUT/bin/fuzz_target" "$OUT/corpus" -max_total_time="$BUDGET" -timeout="$(cat "$OUT/fuzz_timeout" 2>/dev/null || echo 25)" -max_len=1048576 \
          -rss_limit_mb=8192 -artifact_prefix="$OUT/crashes/" ${DICT:+-dict="$DICT"} \
          $([ -s "$OUT/dict" ] && echo -dict="$OUT/dict") \
          -fork=1 -ignore_crashes=1 -ignore_timeouts=1 -ignore_ooms=1 \
          -print_final_stats=1 > "$OUT/logs/libfuzzer.log" 2>&1 || true ;;
    esac
    echo "crash files: $(find "$OUT/crashes" -type f | wc -l)"
    # A job that ends early looks green and reports nothing. Say what the
    # engine itself claims it did, so a short window cannot hide.
    if [ -s "$OUT/logs/libfuzzer.log" ]; then
      end=$(grep -a -E 'Done [0-9]+ runs' "$OUT/logs/libfuzzer.log" | tail -1 || true)
      alr=$(grep -ac 'ALARM\|ERROR:\|deadly signal' "$OUT/logs/libfuzzer.log" 2>/dev/null || echo 0)
      fk=$(grep -ac '#fork:' "$OUT/logs/libfuzzer.log" 2>/dev/null || echo 0)
      dn=$(grep -ac 'Done [0-9]* runs' "$OUT/logs/libfuzzer.log" 2>/dev/null || echo 0)
      lc=$(grep -aoE 'cov: *[0-9]+' "$OUT/logs/libfuzzer.log" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo 0)
      ls1=$(wc -l < "$OUT/logs/libfuzzer.log" 2>/dev/null || echo 0)
      script_rev=$(git -C "$(dirname "$0")/.." rev-parse --short HEAD 2>/dev/null || echo unknown)
      echo "::notice::fuzz end target=$TARGET engine=libfuzzer script=$script_rev alarms=$alr fork_lines=$fk done_lines=$dn last_cov=$lc log_lines=$ls1 log_end=${end:-none}"
    fi
    if [ -s "$OUT/logs/afl.log" ]; then
      end=$(grep -a -o 'Fuzzing ended\|Fuzzers are done\|Program abort' "$OUT/logs/afl.log" | tail -1 || true)
      echo "::notice::fuzz end target=$TARGET engine=afl log_end=${end:-none}"
    fi
    ;;
  fuzz-parallel)
    # Same engines, N workers on one box, all sharing one corpus. Used on the
    # long-lived cloud box; the runners keep using the single-worker mode.
    WORKERS="${6:-4}"
    engine=$(cat "$OUT/engine")
    mkdir -p "$OUT/crashes" "$OUT/logs"
    case "$engine" in
      afl)
        export AFL_SKIP_CPUFREQ=1 AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES=1 AFL_NO_UI=1 AFL_NO_AFFINITY=1
        export ASAN_OPTIONS="abort_on_error=1:detect_leaks=0:allocator_may_return_null=1:symbolize=0"
        cmd=$(cat "$OUT/cmd" 2>/dev/null || echo "@@")
        set -- $cmd
        bin="$OUT/bin/$1"; shift
        i=0
        while [ "$i" -lt "$WORKERS" ]; do
          if [ "$i" -eq 0 ]; then role="-M m0"; else role="-S s$i"; fi
          afl-fuzz $role -i "$OUT/corpus" -o "$OUT/afl" -V "$BUDGET" -m none -t 2000+ \
            ${DICT:+-x "$DICT"} -- "$bin" "$@" > "$OUT/logs/afl-$i.log" 2>&1 &
          i=$((i + 1))
        done
        wait
        find "$OUT/afl" -path '*/crashes/id:*' -type f -exec cp {} "$OUT/crashes/" \; 2>/dev/null || true
        for q in "$OUT"/afl/*/queue/id:*; do
          [ -f "$q" ] || continue
          cp -n "$q" "$OUT/corpus/queue-$(basename "$q" | tr -c 'A-Za-z0-9._-' '_')" 2>/dev/null || true
        done ;;
      libfuzzer)
        export ASAN_OPTIONS="abort_on_error=1:detect_leaks=0:allocator_may_return_null=1:symbolize=1"
        tmo=$((BUDGET + 180)); [ "$tmo" -lt 600 ] && tmo=600
        ( cd "$OUT/logs" && timeout -s INT "$tmo" "$OUT/bin/fuzz_target" "$OUT/corpus" \
            -jobs="$WORKERS" -workers="$WORKERS" -max_total_time="$BUDGET" \
            -timeout="$(cat "$OUT/fuzz_timeout" 2>/dev/null || echo 25)" -max_len=1048576 \
            -rss_limit_mb=8192 -artifact_prefix="$OUT/crashes/" \
            $([ -s "$OUT/dict" ] && echo -dict="$OUT/dict") \
            -ignore_crashes=1 -ignore_timeouts=1 -ignore_ooms=1 -print_final_stats=1 \
            > "$OUT/logs/libfuzzer.log" 2>&1 || true ) ;;
    esac
    echo "crash files: $(find "$OUT/crashes" -type f | wc -l)"
    ;;
  summarise)
    echo "summarise: TARGET=$TARGET WORK=$WORK OUT=$OUT"
    { ls -la "$OUT"; ls -la "$OUT/afl"; } 2>&1 | head -30 || true
    engine=$(cat "$OUT/engine" 2>/dev/null || echo unknown)
    execs=0; cov=null; unit="edges"
    case "$engine" in
      afl)
        # Sum every instance's execs; take the highest edge count (all instances
        # share one corpus, so the max is the fleet's coverage).
        for st in $(find "$OUT/afl" -name fuzzer_stats 2>/dev/null || true); do
          e=$(awk -F: '/^execs_done/{gsub(/ /,"",$2);print $2}' "$st" 2>/dev/null || echo 0)
          c=$(awk -F: '/^edges_found/{gsub(/ /,"",$2);print $2}' "$st" 2>/dev/null || echo 0)
          case "$e" in ''|*[!0-9]*) e=0 ;; esac
          case "$c" in ''|*[!0-9]*) c=0 ;; esac
          execs=$((execs + e))
          if [ "$c" -gt "${covmax:-0}" ]; then covmax="$c"; fi
        done
        [ -n "${covmax:-}" ] && cov="$covmax" || cov=null ;;
      libfuzzer)
        # One log for a single worker, fuzz-*.log per worker for -jobs runs.
        for log in $(ls "$OUT"/logs/libfuzzer.log "$OUT"/logs/fuzz-*.log 2>/dev/null || true); do
          # In fork mode every child prints its own stat line, so sum them.
          # A single-process run prints one, and summing one is the same thing.
          e=$(grep -oE 'stat::number_of_executed_units: *[0-9]+' "$log" 2>/dev/null | grep -oE '[0-9]+' | awk '{s+=$1} END{print s+0}' || echo 0)
          if [ "${e:-0}" -eq 0 ]; then
            e=$(grep -oE 'Done [0-9]+ runs' "$log" 2>/dev/null | grep -oE '[0-9]+' | awk '{s+=$1} END{print s+0}' || echo 0)
          fi
          # Fork mode prints neither a stat line nor a closing "Done N runs";
          # its only execution count is the "#<runs>: cov: ..." progress line.
          if [ "${e:-0}" -eq 0 ]; then
            e=$(grep -aoE '^#[0-9]+:' "$log" 2>/dev/null | tail -1 | tr -dc '0-9' || echo 0)
          fi
          c=$(grep -oE 'cov: *[0-9]+' "$log" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo 0)
          case "$e" in ''|*[!0-9]*) e=0 ;; esac
          case "$c" in ''|*[!0-9]*) c=0 ;; esac
          execs=$((execs + e))
          if [ "$c" -gt "${covmax:-0}" ]; then covmax="$c"; fi
        done
        [ -n "${covmax:-}" ] && cov="$covmax" || cov=null ;;
    esac
    python3 - "$OUT" "$TARGET" "$engine" "$execs" "$cov" "$unit" <<'PY' > "$OUT/summary.json" || true
import hashlib, json, os, sys
out, target, engine, execs, cov, unit = sys.argv[1:7]
ids = []
for name in sorted(os.listdir(os.path.join(out, "crashes"))):
    p = os.path.join(out, "crashes", name)
    if os.path.isfile(p):
        h = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
        ids.append(h)
print(json.dumps({
    "target": target,
    "engine": engine,
    "execs": int(execs or 0),
    "coverage": int(cov) if str(cov).isdigit() else None,
    "coverage_unit": unit,
    "crashes": len(ids),
    "crash_ids": ids,
    "status": "ok",
}, indent=1))
PY
    [ -s "$OUT/summary.json" ] || \
      echo '{"target": "'"$TARGET"'", "status": "summary_failed", "execs": 0, "crashes": 0, "crash_ids": []}' > "$OUT/summary.json"
    cat "$OUT/summary.json"
    ;;
  annotate-crashes)
    # Publish the top frames of a crash only when the first frame that names a
    # source file is inside the target tree. A frame in the harness or in libc
    # is noise, and a function name from the target library is safe to show.
    n=0
    for f in "$OUT"/crashes/*; do
      [ -f "$f" ] || continue
      n=$((n + 1))
      [ "$n" -gt 3 ] && break
      out=$(ASAN_OPTIONS=abort_on_error=1:detect_leaks=0:allocator_may_return_null=1:symbolize=1 \
            timeout 30 "$OUT/bin/fuzz_target" "$f" 2>&1 || true)
      # Publish the crash class only: a category word, never a symbol, frame or input.
      cls=unknown
      case "$(basename "$f")" in
        slow-unit-*) cls=slow-unit ;;
        timeout-*) cls=timeout ;;
        leak-*) cls=leak ;;
        oom-*|out-of-memory-*) cls=out-of-memory ;;
      esac
      case "$out" in
        *AddressSanitizer*heap-buffer-overflow*) cls=heap-buffer-overflow ;;
        *AddressSanitizer*stack-buffer-overflow*) cls=stack-buffer-overflow ;;
        *AddressSanitizer*global-buffer-overflow*) cls=global-buffer-overflow ;;
        *AddressSanitizer*use-after-free*) cls=use-after-free ;;
        *AddressSanitizer*double-free*) cls=double-free ;;
        *AddressSanitizer*SEGV*) cls=segv ;;
        *AddressSanitizer*allocation-size-too-big*) cls=allocation-size-too-big ;;
        *AddressSanitizer*out-of-memory*) cls=out-of-memory ;;
        *"runtime error"*) cls=ubsan-runtime-error ;;
        *ALARM*|*timeout*) cls=timeout ;;
        *libFuzzer*deadly*signal*) cls=deadly-signal ;;
      esac
      case "$out" in
        *AddressSanitizer*|*"runtime error"*) : ;;
        *) case "$(basename "$f")" in slow-unit-*) cls=slow-unit ;; esac ;;
      esac
      if command -v sha256sum >/dev/null 2>&1; then
        echo "::notice::crash target=$TARGET class=$cls artifact=$(basename "$f") bytes=$(wc -c < "$f") sha256=$(sha256sum "$f" | cut -d' ' -f1)"
      else
        echo "::notice::crash target=$TARGET class=$cls artifact=$(basename "$f") bytes=$(wc -c < "$f")"
      fi
      frames=$(printf '%s\n' "$out" | grep -E '^ +#[0-9]+ ' | head -6 || true)
      first=$(printf '%s\n' "$frames" | grep -oE '/[^ ]+\.(c|cpp|cc):[0-9]+' | head -1 || true)
      case "${first:-}" in
        "$WORK"/*)
          echo "::error::crash in $TARGET first library frame $first"
          printf '%s\n' "$frames" | sed 's/^/::error::/' || true ;;
        *)
          echo "::notice::crash in $TARGET not published: first source frame is ${first:-none} (not inside the target)" ;;
      esac
    done
    ;;
  encrypt)
    n=$(find "$OUT/crashes" -type f | wc -l)
    # Labels and stacks never leave this bundle in the clear.
    python3 - "$OUT" "$TARGET" <<'PY' > "$OUT/labels.json" || true
import json, os, subprocess, sys
out, target = sys.argv[1:3]
labels = []
for name in sorted(os.listdir(os.path.join(out, "crashes"))):
    p = os.path.join(out, "crashes", name)
    if not os.path.isfile(p):
        continue
    site = "unlabelled"
    try:
        r = subprocess.run([os.path.join(out, "bin", "fuzz_target"), p], capture_output=True, timeout=30)
        txt = (r.stderr or b"").decode("utf-8", "replace")
        for line in txt.splitlines():
            if "JB2Image.cpp:652" in line or "JB2Image.cpp:660" in line:
                site = "djvulibre scanruns 652/660"; break
            if ":911" in line and "djvu" in line.lower():
                site = "djvulibre decode:911"; break
            if ".cpp:" in line or ".c:" in line:
                site = line.strip()[:200]; break
    except Exception as exc:
        site = "harness-error: %s" % exc
    labels.append({"file": name, "site": site})
print(json.dumps({"target": target, "labels": labels}, indent=1))
PY
    if [ "$n" -eq 0 ]; then
      echo "no crashes; nothing to encrypt"
      rm -f "$OUT/bundle-$TARGET.tar.gz.enc"
      exit 0
    fi
    if [ -z "${FUZZ_PASSPHRASE:-}" ]; then
      echo "::error::crashes exist but FUZZ_PASSPHRASE is not set; refusing to upload unencrypted"
      exit 1
    fi
    tar -C "$OUT" -czf "$OUT/bundle-$TARGET.tar.gz" crashes logs labels.json
    openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
      -in "$OUT/bundle-$TARGET.tar.gz" -out "$OUT/bundle-$TARGET.tar.gz.enc" -pass env:FUZZ_PASSPHRASE
    rm -f "$OUT/bundle-$TARGET.tar.gz"
    ls -l "$OUT/bundle-$TARGET.tar.gz.enc"
    ;;
  *) echo "unknown mode $MODE"; exit 1 ;;
esac
