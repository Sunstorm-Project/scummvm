PKG_CODE="SSTscumm"
VERSION="2026.2.0"
URL="https://downloads.scummvm.org/frs/scummvm/2026.2.0/scummvm-2026.2.0.tar.gz"
SHA256="b5cb49b60c21020c3cd6c1bed774dc9d45687a734b1a41998ae02731359421a1"

build_scummvm() {
    banner "Building: scummvm ${VERSION}"
    local staging_destination="${STAGING}/scummvm"
    local source_directory="${WORK}/scummvm-${VERSION}"
    rm -rf "$staging_destination" "${source_directory}"

    ensure_deps scummvm

    download "${URL}" "${SOURCES}/scummvm-${VERSION}.tar.gz"
    verify_sha256 "${SOURCES}/scummvm-${VERSION}.tar.gz" "${SHA256}"
    cd "$WORK" && tar xf "${SOURCES}/scummvm-${VERSION}.tar.gz"

    cd "${source_directory}"

    local upstream_gui_checksums
    upstream_gui_checksums="$(find gui -type f -print0 | sort -z | xargs -0 sha256sum)"

    # Patch configure to support dynamic plugins on Solaris.
    # ScummVM's plugin case only covers Linux/BSD/Darwin — add Solaris
    # by extending the Linux case to also match solaris*.
    log "  Patching configure for Solaris plugin support..."
    sed -i 's/linux\* | gnu\* | k\*bsd\*-gnu\*)/solaris* | linux* | gnu* | k*bsd*-gnu*)/' configure

    # Keep upstream GUI dirty-widget flushing. _redrawStatus only tracks
    # dialog-level redraws; disabled does not mean no widgets changed.

    # Patch 3: Fix off_t → int64 conversion error (GCC 15 strict mode).
    # Solaris 7 off_t may be a distinct typedef incompatible with int64_t.
    # Use an intermediate variable to avoid the implicit conversion.
    log "  Patching posix-iostream.cpp for off_t/int64 type incompatibility..."
    # GCC 15 considers Solaris off_t incompatible with int64 even though both
    # are long long.  Bypass the fstat optimization — use parent's fseek/ftell.
    sed -i '/int64 PosixIoStream::size/,/^}/{
        /^int64/!{/^}/!d}
        s/^int64 PosixIoStream::size.*const {/int64 PosixIoStream::size() const { return StdioStream::size();/
        s/^}/}/
    }' backends/fs/posix/posix-iostream.cpp

    # Core GUI behaviour, including dirty-widget flush and shading, stays
    # upstream. Optimize framebuffer presentation rather than GUI semantics.

    # Patch 5: Reduce audio sample rate from 44100 to 11025 Hz.
    # The SS-4's 110MHz CPU can't mix 44100Hz stereo without choppy audio,
    # and even 22050 Hz left enough mixer cost that the intro audio came
    # out distorted/choppy.  Classic SCUMM games are 11025 Hz natively
    # (SFX = no quality loss); FM-TOWNS CD tracks downsample but the
    # extra headroom for the renderer + main thread is the better trade
    # on this hardware.
    log "  Reducing audio sample rate to 11025 Hz..."
    sed -i 's/#define SAMPLES_PER_SEC 44100/#define SAMPLES_PER_SEC 11025/' backends/mixer/sdl/sdl-mixer.cpp

    # Patch 5b: Bump default audio buffer size from 45 ms to ~100 ms.  Our
    # native sparcfb scaleAndBlit at scale=3 takes 50-100 ms; with a 45 ms
    # buffer (which rounds down to 512 samples at 22050 Hz, ~23 ms actual)
    # the SDL audio thread underruns whenever the main thread is blitting
    # and the output skips/clicks.  100 ms config rounds to 2048 samples
    # at 22050 Hz (~93 ms actual) — one full blit of cushion.  Tested
    # 200 ms (4096 samples) badly: lumpy mixer-callback scheduling tanked
    # fps from 7→3 fps at scale=3, audio thread monopolizing CPU in big
    # bursts.  100 ms is the goldilocks — enough for one underrun, not so
    # much that the mixer-burst itself starves the main thread.
    log "  Increasing audio buffer cushion to ~100 ms..."
    sed -i 's|samples = freq / (1000.0 / 45);|samples = freq / (1000.0 / 100); /* SST: SS-4 needs some cushion, not too much */|' backends/mixer/sdl/sdl-mixer.cpp

    # Patch 6: Reduce SDL timer frequency from 10ms (100Hz) to 50ms (20Hz).
    # On 110MHz MicroSPARC-II, the timer callback (mutex acquire + priority
    # queue manipulation) at 100Hz steals measurable CPU. Adventure games
    # don't need sub-50ms timer precision.
    log "  Patching SDL timer interval for low-power SPARC..."
    sed -i 's/SDL_AddTimer(10,/SDL_AddTimer(50,/' backends/timer/sdl/sdl-timer.cpp

    # Patch 6: Bypass SDL_Renderer texture path — use direct window surface.
    # ScummVM's SDL2 compat creates a renderer+texture, then copies the entire
    # surface to the texture every frame (SDL_UpdateTexture).  On 110MHz SPARC,
    # these copies cost ~10ms/frame.  Patch SDL_SetVideoMode to return the window
    # surface directly, and SDL_UpdateRects to use SDL_UpdateWindowSurfaceRects.
    log "  Patching ScummVM to bypass SDL_Renderer texture copies..."
    # Replace the renderer+texture creation with window surface access.
    # Rewrite SDL_SetVideoMode to skip renderer/texture and return window surface.
    cat > /tmp/sparcfb_sdl_compat_patch.py << 'PYEOF'
import re, sys

filepath = sys.argv[1]
with open(filepath, 'r') as f:
    content = f.read()

# Replace SDL_UpdateRects to use window surface directly instead of texture
old_update = 'SDL_UpdateTexture(_screenTexture, nullptr, screen->pixels, screen->pitch);'
new_update = '''/* SST: bypass texture — copy dirty rects from _hwScreen to window surface,
     * then present via SDL_UpdateWindowSurfaceRects. */
    {
        SDL_Surface *ws = SDL_GetWindowSurface(_window->getSDLWindow());
        if (ws) {
            /* SST: when ws is INDEX8 (sparcfb SPARCFB_INDEX8=1) keep its
             * palette in sync so the RGB565 -> INDEX8 blit color-matches
             * against meaningful colors instead of the all-white default.
             * Three cases:
             *   1) screen (= _hwScreen) is INDEX8: copy its palette.
             *   2) _screen (game surface) is INDEX8 (most LucasArts SCUMM
             *      games): copy that — _hwScreen is RGB565 but _screen is
             *      the engine\\'s 256-color paletted surface.
             *   3) Fallback: 6x6x6 cube + grays so any RGB565 pixel finds
             *      a near neighbor (for FM-TOWNS-style 16-bit engines). */
            if (ws->format && ws->format->palette) {
                static SDL_Color sst_cube[256];
                static bool sst_cube_init = false;
                if (!sst_cube_init) {
                    static const Uint8 lvl[6] = {0,51,102,153,204,255};
                    for (int i = 0; i < 216; i++) {
                        sst_cube[i].r = lvl[i/36];
                        sst_cube[i].g = lvl[(i/6)%6];
                        sst_cube[i].b = lvl[i%6];
                        sst_cube[i].a = 255;
                    }
                    for (int i = 216; i < 232; i++) {
                        Uint8 g = (Uint8)(((i - 216) * 255) / 15);
                        sst_cube[i].r = sst_cube[i].g = sst_cube[i].b = g;
                        sst_cube[i].a = 255;
                    }
                    for (int i = 232; i < 256; i++) {
                        sst_cube[i].r = sst_cube[i].g = sst_cube[i].b = 0;
                        sst_cube[i].a = 255;
                    }
                    sst_cube_init = true;
                }
                if (screen && screen->format && screen->format->palette) {
                    SDL_SetPaletteColors(ws->format->palette,
                                         screen->format->palette->colors, 0, 256);
                } else if (_screen && _screen->format && _screen->format->palette) {
                    SDL_SetPaletteColors(ws->format->palette,
                                         _screen->format->palette->colors, 0, 256);
                } else {
                    SDL_SetPaletteColors(ws->format->palette, sst_cube, 0, 256);
                }
            }
#ifdef SST_PROFILE_BYPASS
            static unsigned int g_sst_byp_blits = 0, g_sst_byp_pres = 0;
            static int g_sst_byp_calls = 0;
            unsigned int sst_b0 = SDL_GetTicks();
#endif
            int i;
            for (i = 0; i < numrects; i++)
                SDL_BlitSurface(screen, &rects[i], ws, &rects[i]);
#ifdef SST_PROFILE_BYPASS
            unsigned int sst_b1 = SDL_GetTicks();
#endif
            SDL_UpdateWindowSurfaceRects(_window->getSDLWindow(), rects, numrects);
#ifdef SST_PROFILE_BYPASS
            unsigned int sst_b2 = SDL_GetTicks();
            g_sst_byp_blits += sst_b1 - sst_b0;
            g_sst_byp_pres  += sst_b2 - sst_b1;
            if (++g_sst_byp_calls >= 100) {
                warning("bypass: calls=%d blits=%ums updates=%ums",
                        g_sst_byp_calls, g_sst_byp_blits, g_sst_byp_pres);
                g_sst_byp_calls = 0;
                g_sst_byp_blits = g_sst_byp_pres = 0;
            }
#endif
        }
    }
    return;
    /* original texture path disabled: */
    if (0) SDL_UpdateTexture(_screenTexture, nullptr, screen->pixels, screen->pitch);'''

content = content.replace(old_update, new_update)

# Make _hwScreen share the window surface pixel buffer (zero-copy bypass).
# Instead of creating an independent surface, wrap the window surface pixels.
# _hwScreen stays independent — our SDL_UpdateRects bypass copies dirty rects
# from _hwScreen to the window surface via SDL_BlitSurface.

# In internUpdateScreen, skip SDL_RenderPresent since we bypass the renderer
old_present = 'SDL_RenderPresent(_renderer);'
new_present = '/* SST: skip — using window surface path */ (void)_renderer;'

content = content.replace(old_present, new_present, 1)

with open(filepath, 'w') as f:
    f.write(content)

print("Patched SDL renderer bypass")
PYEOF
    python3 /tmp/sparcfb_sdl_compat_patch.py backends/graphics/surfacesdl/surfacesdl-graphics.cpp

    # Patch 7: Skip _screen→_tmpscreen intermediate blit when extraPixels==0
    # AND the source/dest pixel formats match.  The Normal scaler (used at
    # 1x) needs 0 extra border pixels, so the intermediate _tmpscreen copy
    # is pure overhead — when formats match we make the scaler read
    # directly from _screen.  When formats DON'T match (e.g. FM-TOWNS games
    # use RGB555 _screen but _hwScreen is RGB565), the SDL_BlitSurface
    # MUST run because it's the only step that converts pixel formats.
    # Skipping it in that case gives byte-misinterpreted (heavily green-
    # cast) output for the entire game viewport.
    log "  Patching internUpdateScreen to skip redundant surface blit..."
    sed -i '/Shift rect since some scalers need/,/we want to avoid mem access crashes/c\
			\/\* SST: skip _screen->_tmpscreen blit when extraPixels==0 (Normal\
			 \* scaler) AND formats match.  RGB555 _screen != RGB565 _hwScreen\
			 \* (FM-TOWNS) needs the SDL_BlitSurface for format conversion. \*\/\
			bool _sst_fmt_match = (origSurf->format->format == _hwScreen->format->format);\
			bool _sst_skip_blit = (_extraPixels == 0) \&\& _sst_fmt_match;\
			if (!_sst_skip_blit) { dst.x += _maxExtraPixels; dst.y += _maxExtraPixels; }' backends/graphics/surfacesdl/surfacesdl-graphics.cpp
    # Skip the blitSurface call only when both conditions hold
    sed -i 's/if (!blitSurface(origSurf, r, srcSurf, \&dst))/if (!_sst_skip_blit \&\& !blitSurface(origSurf, r, srcSurf, \&dst))/' backends/graphics/surfacesdl/surfacesdl-graphics.cpp
    # When skipping, use origSurf as srcSurf for the scaler
    sed -i '/SDL_LockSurface(srcSurf);/{
        i\		if (_extraPixels == 0 && origSurf->format->format == _hwScreen->format->format) srcSurf = origSurf;
    }' backends/graphics/surfacesdl/surfacesdl-graphics.cpp

    # Fix companion to Patch 7: the scaler invocation unconditionally added
    # _maxExtraPixels to src_x/src_y, but origSurf has no padding when we
    # skip the intermediate blit.  That overruns by _maxExtraPixels (=8 for
    # the HQ family) in both axes — produces a cyclic shift that manifests
    # as the verb-bar "ush/ull/ive" (missing P/P/G).  Use _maxExtraPixels
    # only when the intermediate blit ran (i.e. when not skipping).
    log "  Fixing scaler source offset for skipped intermediate blit..."
    sed -i 's|_scaler->scale((byte \*)srcSurf->pixels + (src_x + _maxExtraPixels) \* bpp + (src_y + _maxExtraPixels) \* srcPitch, srcPitch,|int _srcExtra = ((_extraPixels == 0) \&\& (origSurf->format->format == _hwScreen->format->format)) ? 0 : _maxExtraPixels;\n\t\t\t\t_scaler->scale((byte *)srcSurf->pixels + (src_x + _srcExtra) * bpp + (src_y + _srcExtra) * srcPitch, srcPitch,|' backends/graphics/surfacesdl/surfacesdl-graphics.cpp

    # Patch 8: Force performance-optimal defaults for SPARC.
    # - Disable aspect ratio correction (adds stretch200To240 pass per frame)
    # - Disable filtering (forces nearest-neighbor, avoids bilinear cost)
    log "  Setting performance defaults for SPARC..."
    sed -i 's/_videoMode.aspectRatioCorrection = ConfMan.getBool("aspect_ratio");/_videoMode.aspectRatioCorrection = false; \/\* SST: disabled for SPARC perf \*\//' backends/graphics/surfacesdl/surfacesdl-graphics.cpp
    sed -i 's/_videoMode.filtering = ConfMan.getBool("filtering");/_videoMode.filtering = false; \/\* SST: nearest-neighbor for SPARC perf \*\//' backends/graphics/surfacesdl/surfacesdl-graphics.cpp

    # NOTE: Custom SparcFb native backend (sparcfb-graphics.h/.cpp) is written
    # but disabled pending runtime resolution switching to 640x400.
    # The files live in packages/scummvm/patches/ for future use.

    # SST diagnostic patches (compile-time gated; harmless when -D not set):
    #   sst-profile-scummloop.patch   waitForTimer inner-loop nanosecond timers
    #                                 [-DSST_PROFILE_WFTLOOP]
    #   sst-deltacap.patch            optional cap on per-tick delta passed to
    #                                 scummLoop, runtime-controlled via env
    #                                 [-DSST_DELTACAP, env SST_DELTACAP_MAX]
    #   sst-synthetic-time.patch      slow OSystem_SDL::getMillis() by integer
    #                                 divider, runtime-controlled via env
    #                                 [-DSST_GETMILLIS_SCALE, env SST_GETMILLIS_DIV]
    # All three are env-gated at runtime so a single binary can A/B-test each
    # knob without rebuilding.
    # GCC 15 + scummvm common/forbidden.h: stdio.h's vfscanf decl pulls FILE
    # into scope before posix-fs.cpp's first FORBIDDEN_SYMBOL_EXCEPTION_FILE
    # would take effect (forbidden.h redefines FILE to a poison symbol). Add
    # the FILE exception alongside the existing exception block.
    log "  Patching posix-fs.cpp to permit FILE under GCC 15..."
    sed -i '0,/#define FORBIDDEN_SYMBOL_EXCEPTION_time_h/s//#define FORBIDDEN_SYMBOL_EXCEPTION_FILE\n#define FORBIDDEN_SYMBOL_EXCEPTION_time_h/' backends/fs/posix/posix-fs.cpp

    # Same forbidden.h vs vfscanf collision hits any engine that
    # transitively pulls stdio.h before scummsys.h's forbidden.h gets a
    # chance to declare exceptions (Ultima Nuvie via lua, Kyra, etc.).
    # Patch scummsys.h itself so FILE is always whitelisted under our
    # build — the "forbid FILE" warning catches developers reaching for
    # libc fopen/fread instead of Common::File, and we don't need that
    # protection on the SS-4 deployment.
    log "  Patching common/scummsys.h to permit FILE globally..."
    sed -i 's|#include "common/forbidden.h"|#define FORBIDDEN_SYMBOL_EXCEPTION_FILE\n#include "common/forbidden.h"|' common/scummsys.h

    # AGS engine declares a hard dep on libmad for MP3 audio.  We don't
    # ship libmad in our sysroot — the AGS games we care about (free /
    # fan-made: HeroinesQuest, Clotilde, KQ4Retold) use OGG/WAV, not
    # MP3, so the dep is dead weight.  Drop "mad" from AGS's required-
    # deps list so configure stops disabling the engine for missing MAD.
    log "  Patching engines/ags/configure.engine to drop libmad hard dep..."
    sed -i 's|^add_engine ags "Adventure Game Studio" yes "" "" "16bit mad"|add_engine ags "Adventure Game Studio" yes "" "" "16bit"|' \
        engines/ags/configure.engine

    # SST bppmidi backend: writes raw MIDI to /dev/bppmidi0 (SS-4 parallel
    # port -> passive DB-25/DIN adapter -> MT-32).  Drop-in MidiDriver
    # subclass; no OSS /dev/sequencer handshake (the bppmidi kernel module
    # accepts a raw byte stream, no SNDCTL_* ioctls).  Guarded by
    # USE_BPPMIDI in CXXFLAGS so this only activates for SPARC builds.
    log "  Installing bppmidi MidiDriver backend..."
    cp "${PACKAGES_DIR}/scummvm/patches/bppmidi.cpp" backends/midi/
    sed -i 's|midi/seq.o|midi/seq.o \\\n\tmidi/bppmidi.o|' backends/module.mk
    # Static plugins must also be hooked into base/plugins.cpp's
    # LINK_PLUGIN list — without this the linker discards bppmidi.o
    # because nothing references its global static REGISTER_PLUGIN_STATIC
    # initializer.  Insert immediately after LINK_PLUGIN(NULL) so it's
    # always present (gated only on USE_BPPMIDI in CXXFLAGS).
    sed -i '/LINK_PLUGIN(NULL)$/a\
\t\t#if defined(USE_BPPMIDI)\
\t\tLINK_PLUGIN(BPPMIDI)\
\t\t#endif' base/plugins.cpp

    # SST native sparcfb graphics manager (X11-free).
    # Subclasses SurfaceSdlGraphicsManager. Engine writes INDEX8 directly
    # to our shadow buffer; updateScreen() does pixel-replicate scale and
    # writes once to /dev/fb via sparc_fb library. Palette goes straight
    # to the BT458 RAMDAC (no pixel rerasterizing on palette cycling).
    # Pipeline collapses to ONE copy + scale per frame (vs the SDL path's
    # 5 copies + 2 format conversions).
    log "  Installing SparcFbGraphicsManager (native 8-bit backend)..."
    cp "${PACKAGES_DIR}/scummvm/patches/sparcfb-graphics-noX.h" \
       backends/graphics/surfacesdl/
    cp "${PACKAGES_DIR}/scummvm/patches/sparcfb-graphics-noX.cpp" \
       backends/graphics/surfacesdl/
    # Add the new object to the SDL backend module list.
    sed -i 's|graphics/surfacesdl/surfacesdl-graphics.o|graphics/surfacesdl/surfacesdl-graphics.o \\\n\tgraphics/surfacesdl/sparcfb-graphics-noX.o|' backends/module.mk
    # Patch sdl.cpp: instantiate native backend at the factory site,
    # gated on -DSPARCFB_NATIVE_BACKEND so we can A/B-test by toggling
    # the define (no env-var runtime gate — header include must be too).
    sed -i 's|_graphicsManager = new SurfaceSdlGraphicsManager(_eventSource, _window);|#ifdef SPARCFB_NATIVE_BACKEND\n\t\t\t_graphicsManager = new SparcFbGraphicsManager(_eventSource, _window);\n#else\n\t\t\t_graphicsManager = new SurfaceSdlGraphicsManager(_eventSource, _window);\n#endif|' backends/platform/sdl/sdl.cpp
    sed -i '/#include "backends\/graphics\/surfacesdl\/surfacesdl-graphics.h"/a\
#ifdef SPARCFB_NATIVE_BACKEND\
#include "backends/graphics/surfacesdl/sparcfb-graphics-noX.h"\
#endif' backends/platform/sdl/sdl.cpp

    log "  Applying SST diagnostic patches..."
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-profile-scummloop.patch" \
        || { log "  sst-profile-scummloop.patch FAILED"; return 1; }
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-skip-towns-callsite.patch" \
        || { log "  sst-skip-towns-callsite.patch FAILED"; return 1; }
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-deltacap.patch" \
        || { log "  sst-deltacap.patch FAILED"; return 1; }
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-synthetic-time.patch" \
        || { log "  sst-synthetic-time.patch FAILED"; return 1; }
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-fast-555-565.patch" \
        || { log "  sst-fast-555-565.patch FAILED"; return 1; }
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-profile-surface.patch" \
        || { log "  sst-profile-surface.patch FAILED"; return 1; }
    # Force scumm's updatePalette to push the full palette every call —
    # required for the sparcfb native backend (BT458 RAMDAC needs every
    # palette change pushed via setPalette).
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-force-palette-push.patch" \
        || { log "  sst-force-palette-push.patch FAILED"; return 1; }
    # Force v3 FM-TOWNS games (Indy3, LOOM, MI1) into the 8-bit code path,
    # bypassing the 16-bit RGB555 surface that scumm normally allocates.
    # The 8-bit path writes palette indices directly to lockScreen()'s
    # surface, which is what the sparcfb native backend consumes.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-towns-8bit.patch" \
        || { log "  sst-towns-8bit.patch FAILED"; return 1; }
    # Companion to sst-towns-8bit: TownsScreen::update() unconditionally
    # writes uint16 to lockScreen() when USE_RGB_COLOR is defined.  Make it
    # dispatch on _pixelFormat.bytesPerPixel so a 1bpp backend gets uint8
    # writes instead.  Adds the missing uint8 template instantiations.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-towns-screen-8bit.patch" \
        || { log "  sst-towns-screen-8bit.patch FAILED"; return 1; }
    # Per-callback timing inside MixerImpl::mixCallback — splits mutex
    # acquisition wait time from actual mix work, counts active channels.
    # SST_MIXER_PROFILE=1 enables logging.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-mixer-profile.patch" \
        || { log "  sst-mixer-profile.patch FAILED"; return 1; }
    # SDL2 audio queue mode: drives audio from the main thread via
    # SDL_QueueAudio() instead of running the mixer inside SDL's audio
    # LWP.  Cures the choppy/300ms-burst pattern on single-CPU SS-4
    # where the audio LWP gets preempted by the main thread for whole
    # TS quanta and can't refill /dev/audio in time.  Opt-in via env
    # SCUMM_AUDIO_QUEUE=1 (default off — old callback path is preserved).
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-audio-queue-mode.patch" \
        || { log "  sst-audio-queue-mode.patch FAILED"; return 1; }
    # Companion to sst-audio-queue-mode: hook _mixerManager->pump() into
    # OSystem_SDL::delayMillis so the queue gets fed once per wftloop
    # iteration.  No-op when queue mode is disabled.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-pump-in-delaymillis.patch" \
        || { log "  sst-pump-in-delaymillis.patch FAILED"; return 1; }
    # Optional CD-track preload-into-RAM.  When SCUMM_CD_PRELOAD=1, the
    # whole track*.wav (or .ogg/.mp3) is read into memory at open time,
    # eliminating per-mix-callback file I/O.  Uncompressed PCM mix work
    # drops from ~200 ms (disk-bound) to <1 ms (memory).  64 MB per-file
    # cap as a safety net.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-cd-preload.patch" \
        || { log "  sst-cd-preload.patch FAILED"; return 1; }
    # Hand-tuned RateConverter::copyConvert.  Strictly equivalent output
    # to the original, but lifts buffer pointers into locals, batches the
    # refill check, uses arithmetic shifts instead of /256, and unrolls
    # 4x in the stereo->stereo hot path.  Lives in audio/rate.cpp so all
    # engines benefit (not scumm-specific).  Targets the ~180ms mixer
    # cost on 110MHz SPARC v8 / Microsparc-II.
    # Optional SCI class-selector cache. Defaults off until hardware A/B passes.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-sci-selector-cache.patch" \
        || { log "  sst-sci-selector-cache.patch FAILED"; return 1; }
    cp "${PACKAGES_DIR}/scummvm/patches/sst-selector-index-cache.h" engines/sci/engine/

    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-fast-mix.patch" \
        || { log "  sst-fast-mix.patch FAILED"; return 1; }
    # FM-TOWNS / PC-98 FM synth: skip per-sample inner loop in
    # nextTick() when all four operators of a channel are idle (in
    # kEnvReady state).  Each generateOutput() short-circuits anyway
    # in that state, so the loop just burns algorithm-dispatch + setup
    # cycles per sample with no audible effect.  On 110 MHz SPARC v8
    # this is the dominant ~100 ms / mixCallback cost for FM-TOWNS
    # games whose music is CD audio (e.g. Indy3 FM-TOWNS) — the FM
    # voices are silent most of the time but the synth runs anyway.
    # When SFX trigger key-on, the loop kicks back in transparently.
    # Lives in audio/softsynth/fmtowns_pc98 so any FM-TOWNS or PC-98
    # game benefits — not scumm-specific.
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-fm-synth-silent-skip.patch" \
        || { log "  sst-fm-synth-silent-skip.patch FAILED"; return 1; }

    # Short-circuit TownsScreen::update() when no layer pixels are dirty.
    # The function unconditionally calls _system->lockScreen() which on the
    # sparcfb backend triggers a per-tile memcmp diff (~3 ms/frame).  When
    # _dirtyRects is empty the inner transferRect loops are no-ops anyway,
    # so the lock + diff is pure overhead.  Free CPU time goes to the
    # audio mixer LWP (less choppy intro/CD audio).
    log "  Patching TownsScreen::update to skip when no dirty rects..."
    sed -i 's|^void TownsScreen::update() {$|void TownsScreen::update() {\n\tif (_dirtyRects.empty()) return; /* SST: skip lockScreen+composite when nothing changed */|' \
        engines/scumm/gfx_towns.cpp

    # Use elapsed clock time for all Kyra game waits. Coarse Solaris sleeps
    # may exceed the requested duration; never subtract an assumed sleep.
    log "  Patching Kyra waits to use clock deadlines..."
    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/kyra-clock-waits.patch" \
        || { log "  kyra-clock-waits.patch FAILED"; return 1; }

    # Apply the tracked native AGS/cache sources after the generic SST
    # patches. Configure output is regenerated for this sysroot below.
    local hq_overlay="${PACKAGES_DIR}/scummvm/hq-sparc/overlay/scummvm"
    log "  Applying Solaris native AGS/cache source overlay..."
    (cd "$hq_overlay" && tar --exclude='./config.h' --exclude='./config.mk' -cf - .) | tar -xf -

    patch -p1 < "${PACKAGES_DIR}/scummvm/patches/sst-sparcfb-supervised-window.patch" || return 1;

    log "  Verifying upstream core GUI behaviour..."
    printf '%s\n' "$upstream_gui_checksums" | sha256sum -c - > "${LOGS}/scummvm-gui-audit.log" 2>&1 \
        || { log "  Core GUI files differ from upstream"; return 1; }

    # ScummVM has its own configure script (not autoconf).
    # Pass cross-compiler settings via environment and configure flags.
    # -fpermissive: Solaris 7's X11/Xlib.h uses K&R-style declarations
    # ('extern XSetState()' with no return type) which GCC 15 rejects as
    # ISO C++ errors. -fpermissive downgrades these to warnings.
    # -fPIC: required for --enable-plugins on SPARC to avoid
    # "read-only segment has dynamic relocations" at link time.
    # -DNDEBUG: ScummVM's --enable-release sets RELEASE_BUILD but NOT NDEBUG,
    # leaving 43+ assert() calls active in the graphics backend hot path.
    # ScummVM's custom configure doesn't accept separate CPPFLAGS, so
    # include/define flags are folded into CFLAGS/CXXFLAGS intentionally.
    # hot_path_cflags_for picks up traits-driven optimization flags
    # (funroll-loops / prefetch / PGO modes) for hot_paths=yes packages.
    # ScummVM's configure is neither autoconf nor cmake, so no shared
    # driver applies here — splice the hook inline.
    local hot_path_extra
    hot_path_extra="$(hot_path_cflags_for scummvm)"
    # SST diagnostic defines: enable the three runtime-toggleable knobs
    # added by patches/sst-{profile-scummloop,deltacap,synthetic-time}.patch.
    # Each compiles as no-op until its respective env var is set.
    local sst_diag_defs="-DSST_PROFILE_WFTLOOP -DSST_DELTACAP -DSST_GETMILLIS_SCALE -DSST_PROFILE_SURFACE -DSST_PROFILE_BYPASS -DSPARCFB_NATIVE_BACKEND -DUSE_BPPMIDI"
    local scummvm_cflags="${COMMON_CFLAGS} ${COMMON_CPPFLAGS} -fPIC -DNDEBUG ${sst_diag_defs}${hot_path_extra:+ ${hot_path_extra}}"
    local scummvm_cxxflags="${COMMON_CFLAGS} ${COMMON_CPPFLAGS} -I${SYSROOT}${PREFIX}/include/freetype2 -fpermissive -U__STRICT_ANSI__ -fPIC -DNDEBUG ${sst_diag_defs}${hot_path_extra:+ ${hot_path_extra}}"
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
    local scummvm_ldflags="${COMMON_LDFLAGS} -Wl,-z,text -lsparc_fb -lrt ${COMMON_LIBS}"

    log "  Configuring scummvm..."
    CC="${CC}" CXX="${CXX}" \
    CFLAGS="${scummvm_cflags}" \
    CXXFLAGS="${scummvm_cxxflags}" \
    LDFLAGS="${scummvm_ldflags}" \
    ./configure \
        --host=sparc-sun-solaris2.7 \
        --prefix="${PREFIX}" \
        --with-sdl-prefix="${SYSROOT}${PREFIX}" \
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
    logged_make "${LOGS}/scummvm-make.log" -j"${NPROC}"

    log "  Installing scummvm to staging..."
    logged_make "${LOGS}/scummvm-install.log" install DESTDIR="${staging_destination}"

    # Keep the ordinary-user launcher distinct from the engine binary.
    # The shared SSTspfb guardian owns all privileged display operations.
    mkdir -p "${staging_destination}${PREFIX}/libexec/scummvm"
    mv "${staging_destination}${PREFIX}/bin/scummvm" \
        "${staging_destination}${PREFIX}/libexec/scummvm/scummvm.bin"
    install -m 0755 "${PACKAGES_DIR}/scummvm/launch" \
        "${staging_destination}${PREFIX}/bin/scummvm"

    pkg_staging "${PKG_CODE}" "${VERSION}" "${staging_destination}" "${PACKAGES_DIR}/scummvm"
}
# session 2026-04-27: native sparcfb backend palette + FM-TOWNS 8-bit + perf opt
# session 2026-04-27 b
# session 2026-04-27 c audio-100ms
# session 2026-04-27 d mouse-fix + audio-yield + tile-dirty-rects + lockscreen-diff
# session 2026-04-27 e audio-11025
# session 2026-04-27 f mouse re-add + debug + towns short-circuit
# rebuild 1777267324 buffer-300ms
# rebuild 1777267962 mixer-profile
# rebuild 1777268231 mixer-profile-forbidden
# rebuild 1777268521 mixer-profile-allow-top
# rebuild 1777270231 audio-queue-mode
# rebuild 1777271669 cd-preload
# rebuild 1777272633 cd-predownsample
# rebuild 1777273173 cd-predownsample-le
# rebuild 1777275362 fast-mix
# rebuild 1777297481 fm-synth-killswitch
# rebuild 1777298113 fm-synth-silent-skip
# rebuild 1777332106 thc-windowing-call-from-initSize
# rebuild 1777342600 thc-windowing-handle-already-active
# rebuild 1777395069 mouse-geom-debug-print
# rebuild 1777456000 letterbox-detection-and-centered-windowing
# rebuild 1777458000 floor-660
# rebuild 1777460000 disable-letterbox-detection-keep-centered
# rebuild 1777462000 default-no-windowing-just-center-in-fb
# rebuild 1777568000 bppmidi-driver
# rebuild 1777569000 bppmidi-link-plugin
# rebuild 1777570000 bppmidi-sysex-single-write
# rebuild 1777571000 sparcfb-cleanup-on-exit
# rebuild 1777572000 enable-sci32-and-agi
# rebuild 1777573000 dgds + atexit-fb-cleanup + overlay-routing
# rebuild 1777574000 fix-overlay-recursion-stack-overflow
# rebuild 1777575000 forward-showmouse-to-parent-for-overlay-cursor
# rebuild 1777576500 hideOverlay-markAllTilesDirty
# rebuild 1777577000 sparcfb-cleanup-bus-error-guards
# rebuild 1777582000 enable-mm-ultima-kyra
# rebuild 1777582100 enable-mm-ultima-kyra-subengines
# rebuild 1777582200 lua-h-permit-FILE-for-ultima
# rebuild 1777582300 scummsys-permit-FILE-globally
# rebuild 1777583000 sparcfb-detect-non-INDEX8-fall-back-to-sdl
# rebuild 1777660000 enable-ags-engine
# rebuild 1777661000 ags-drop-mad-hard-dep
