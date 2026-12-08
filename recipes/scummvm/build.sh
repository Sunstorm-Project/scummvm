PKG_CODE="SSTscumm"
VERSION="2026.4.0"
URL="https://downloads.scummvm.org/frs/scummvm/${VERSION}/scummvm-${VERSION}.tar.gz"
SHA256="65e01b54b1d1ecd72a2aab10b3e726f204e0b03647408c83d1ba22da7e19d670"

build_scummvm() {
    banner "Building: scummvm ${VERSION}"
    local staging_destination="${STAGING}/scummvm"
    local source_directory="${WORK}/scummvm-${VERSION}"
    local recipe_directory="${PACKAGES_DIR}/scummvm"
    local private_work="${WORK}/scummvm-sdl2"
    local private_stage="${private_work}/stage"
    local private_sdl_prefix="${private_stage}${PREFIX}"
    local private_lib="${PREFIX}/libexec/scummvm/lib"
    rm -rf "${staging_destination}" "${source_directory}" "${private_work}"

    ensure_deps scummvm || return 1
    mkdir -p "${private_work}" "${LOGS}/scummvm-sdl2" || return 1
    patch -s -o "${private_work}/SDL_sparcfb_video.c" \
        "${PACKAGES_DIR}/sdl2/patches/SDL_sparcfb_video.c" \
        "${recipe_directory}/patches/sdl2-sparcfb-private.patch" || return 1

    # Isolate SDL's recipe metadata and keep its headers and libs out of the
    # shared sysroot so applications retain the normal SDL build.
    (
        LOGS="${LOGS}/scummvm-sdl2"
        source "${PACKAGES_DIR}/sdl2/build.sh"
        build_sdl2_tree "${private_stage}" "${private_work}" \
            "${private_work}/SDL_sparcfb_video.c"
    ) || return 1
    sed -i 's|-R${libdir}|-R'"${private_lib}"'|' \
        "${private_sdl_prefix}/bin/sdl2-config" || return 1

    local archive="${SOURCES}/scummvm-${VERSION}.tar.gz"
    download "${URL}" "${archive}" || return 1
    verify_sha256 "${archive}" "${SHA256}" || return 1
    tar xf "${archive}" -C "${WORK}" || return 1
    cd "${source_directory}" || return 1
    git apply --check "${recipe_directory}/patches/solaris-2026.4.patch" || return 1
    git apply "${recipe_directory}/patches/solaris-2026.4.patch" || return 1

    # Keep C-only options out of this C++ configure's compiler probes.
    local hot_path_extra
    hot_path_extra="$(hot_path_cflags_for scummvm)"
    # The SPARC cross compiler does not support loop-array prefetch.
    hot_path_extra="${hot_path_extra//-fprefetch-loop-arrays /}"
    # SST diagnostic defines: enable the three runtime-toggleable knobs
    # added by patches/sst-{profile-scummloop,deltacap,synthetic-time}.patch.
    # Each compiles as no-op until its respective env var is set.
    local sst_diag_defs="-DSST_PROFILE_WFTLOOP -DSST_DELTACAP -DSST_GETMILLIS_SCALE -DSST_PROFILE_SURFACE -DSST_PROFILE_BYPASS -DSPARCFB_NATIVE_BACKEND -DUSE_BPPMIDI"
    local scummvm_cflags="${COMMON_CFLAGS} ${COMMON_CPPFLAGS} -fPIC -DNDEBUG ${sst_diag_defs}${hot_path_extra:+ ${hot_path_extra}}"
    local scummvm_cxxflags="${COMMON_BASE_FLAGS} ${COMMON_CPPFLAGS} -I${SYSROOT}${PREFIX}/include/freetype2 -fpermissive -U__STRICT_ANSI__ -fPIC -DNDEBUG ${sst_diag_defs}${hot_path_extra:+ ${hot_path_extra}}"
    # ScummVM's custom configure lacks a separate LIBS variable, so -l
    # flags are passed via LDFLAGS intentionally.
    #
    # -Wl,-z,text: refuse to emit a shared library with text
    # relocations. Solaris 7's ld.so.1 has an elf_reloc_relacount
    # fast-path that stores directly through the .text mapping without
    # honoring DT_TEXTREL, so a plugin with text relocations SEGVs at
    # dlopen with SEGV_ACCERR. binutils 2.44 defaults to -z notext, so
    # we must force this explicitly; if the link fails, the fix is to
    # make the offending objects -fPIC, never to silence the linker.
    # -lsparc_fb: native graphics backend writes directly to /dev/fb via
    # the sparc_fb C library (BT458 RAMDAC palette + ldd/std blit).
    # -lrt: sched_yield() lives in librt on Solaris 7 (POSIX 1003.1b
    # realtime extensions); the native backend yields between MMIO blit
    # rows so the SDL audio LWP doesn't starve.
    local scummvm_ldflags="-L${private_sdl_prefix}/lib -R${private_lib} ${COMMON_LDFLAGS} -Wl,-z,text -lsparc_fb -lrt ${COMMON_LIBS}"

    log "  Configuring scummvm..."
    CC="${CC}" CXX="${CXX}" \
    CFLAGS="${scummvm_cflags}" \
    CXXFLAGS="${scummvm_cxxflags}" \
    LDFLAGS="${scummvm_ldflags}" \
    ./configure \
        --host=sparc-sun-solaris2.7 \
        --prefix="${PREFIX}" \
        --with-sdl-prefix="${private_sdl_prefix}" \
        --disable-all-engines \
        --enable-engine=scumm,sci,sci32,agi,dgds,mm,mm1,xeen,ultima,akalabeth,ultima1,ultima4,ultima6,ultima8,kyra,lol,eob,ags \
        --opengl-mode=none \
        --disable-opengl-game \
        --enable-release \
        --disable-tts \
        --disable-cloud \
        --disable-seq-midi \
        --disable-imgui \
        --disable-detection-full \
        --disable-tinygl \
        --enable-freetype2 \
        --enable-ogg \
        --enable-vorbis \
        --enable-mad \
        --disable-tremor \
        --with-freetype2-prefix="${SYSROOT}${PREFIX}" \
        --with-png-prefix="${SYSROOT}${PREFIX}" \
        --with-jpeg-prefix="${SYSROOT}${PREFIX}" \
        --with-zlib-prefix="${SYSROOT}${PREFIX}" \
        --with-mad-prefix="${SYSROOT}${PREFIX}" \
        --with-ogg-prefix="${SYSROOT}${PREFIX}" \
        --with-vorbis-prefix="${SYSROOT}${PREFIX}" \
        > "${LOGS}/scummvm-configure.log" 2>&1 \
    || { log "  scummvm configure FAILED:"; tail -30 "${LOGS}/scummvm-configure.log"; return 1; }

    grep -q '^#define USE_FREETYPE2' config.h &&
    grep -q '^#define USE_VORBIS' config.h &&
    grep -q '^#define USE_MAD' config.h \
        || { log "  Required HQ preparation decoder/font support missing"; return 1; }

    log "  Building scummvm..."
    logged_make "${LOGS}/scummvm-make.log" -j"${NPROC}" || return 1

    log "  Installing scummvm to staging..."
    logged_make "${LOGS}/scummvm-install.log" install DESTDIR="${staging_destination}" || return 1

    # Keep the ordinary-user launcher distinct from the engine binary.
    # The shared SSTspfb guardian owns all privileged display operations.
    mkdir -p "${staging_destination}${PREFIX}/libexec/scummvm" || return 1
    mv "${staging_destination}${PREFIX}/bin/scummvm" \
        "${staging_destination}${PREFIX}/libexec/scummvm/scummvm.bin" || return 1
    install -m 0755 "${PACKAGES_DIR}/scummvm/launch" \
        "${staging_destination}${PREFIX}/bin/scummvm" || return 1

    mkdir -p "${staging_destination}${private_lib}" || return 1
    cp -pP "${private_sdl_prefix}/lib"/libSDL2-2.0.so.* \
        "${staging_destination}${private_lib}/" || return 1
    test -f "${staging_destination}${private_lib}/libSDL2-2.0.so.0" || return 1

    local elf_report="${LOGS}/scummvm-elf.log"
    "${CROSS_PREFIX}/bin/${TARGET}-readelf" -h -d \
        "${staging_destination}${PREFIX}/libexec/scummvm/scummvm.bin" \
        > "${elf_report}" || return 1
    if ! grep -q 'Shared library: \[libSDL2-2.0.so.0\]' "${elf_report}" ||
       ! grep -Fq "Library rpath: [${private_lib}:" "${elf_report}"; then
        log "  ScummVM executable does not select its private SDL directory first"
        return 1
    fi
    pkg_staging "${PKG_CODE}" "${VERSION}" "${staging_destination}" "${recipe_directory}"
}
