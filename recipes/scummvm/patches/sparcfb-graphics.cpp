/*
 * sparcfb-graphics.cpp — Native 8-bit graphics backend for SPARCstation 4
 *
 * Subclasses SurfaceSdlGraphicsManager.  When a game engine starts
 * (initSize is called), switches to native 8-bit rendering via sparc_fb.
 * The launcher and overlay fall back to the parent SDL path.
 *
 * Key advantages over the SDL path:
 * - No RGB565 intermediate (game is natively 8-bit)
 * - Palette changes are instant (XStoreColors, no pixel re-render)
 * - Direct DGA blit (no SDL_UpdateTexture overhead)
 * - Full 256-color fidelity (no 3-3-2 approximation)
 *
 * Part of the Sunstorm Project
 */
/* Include X11 headers BEFORE anything else (Solaris 7 Xutil.h needs Xlib.h types) */
#include <X11/Xlib.h>
#include <X11/Xutil.h>

#include "sparcfb-graphics.h"
#include "common/textconsole.h"
#include "common/debug.h"
#include "common/config-manager.h"
#include <SDL_syswm.h>
#include "sparc_fb.h"

#include <string.h>
#include <sys/time.h>

/* Access the opaque sparc_fb context from the void pointer in the header */
#define _sparcfb_ctx ((sparc_fb_context *)_sparcfb_context_ptr)

/* ================================================================
 * X11 helpers — get Display/Window from SDL
 * ================================================================ */

static Display *getX11Display(SdlWindow *sdl_window) {
    SDL_SysWMinfo wm_info;
    SDL_VERSION(&wm_info.version);
    SDL_Window *win = sdl_window->getSDLWindow();
    if (win && SDL_GetWindowWMInfo(win, &wm_info))
        return wm_info.info.x11.display;
    return NULL;
}

static Window getX11Window(SdlWindow *sdl_window) {
    SDL_SysWMinfo wm_info;
    SDL_VERSION(&wm_info.version);
    SDL_Window *win = sdl_window->getSDLWindow();
    if (win && SDL_GetWindowWMInfo(win, &wm_info))
        return wm_info.info.x11.window;
    return None;
}

/* ================================================================
 * Construction / destruction
 * ================================================================ */

SparcFbGraphicsManager::SparcFbGraphicsManager(SdlEventSource *sdlEventSource,
                                                 SdlWindow *window)
    : SurfaceSdlGraphicsManager(sdlEventSource, window),
      _sparcfb_initialized(false),
      _native_pixels(NULL), _native_width(0), _native_height(0), _native_pitch(0),
      _scaled_pixels(NULL), _scaled_width(0), _scaled_height(0), _scaled_pitch(0),
      _scale_factor(3),
      _fb_offset_x(0), _fb_offset_y(0),
      _native_palette_dirty(false),
      _native_x_display(NULL), _native_x_window(None),
      _native_colormap(0), _blank_cursor(None),
      _native_mode(false),
      _native_cursor_pixels(NULL), _native_cursor_w(0), _native_cursor_h(0),
      _native_cursor_hotx(0), _native_cursor_hoty(0),
      _native_cursor_keycolor(0), _native_cursor_visible(false),
      _native_mouse_x(0), _native_mouse_y(0)
{
    _sparcfb_context_ptr = (void *)new sparc_fb_context();
    memset(_sparcfb_context_ptr, 0, sizeof(sparc_fb_context));
    memset(_native_palette, 0, sizeof(_native_palette));

    /* Scale factor: use ConfMan if available, otherwise default 3 */
    if (ConfMan.hasKey("sparcfb_scale"))
        _scale_factor = ConfMan.getInt("sparcfb_scale");
    if (_scale_factor < 1 || _scale_factor > 4)
        _scale_factor = 3;

    /* Initialize sparc_fb */
    if (sparc_fb_init(&(*_sparcfb_ctx)) == 0) {
        _sparcfb_initialized = true;
        debug(1, "sparcfb-gfx: sparc_fb initialized (%dx%d)\n",
                sparc_fb_fb_width(&(*_sparcfb_ctx)),
                sparc_fb_fb_height(&(*_sparcfb_ctx)));
    } else {
        warning("SparcFbGraphicsManager: sparc_fb_init failed, will use SDL fallback");
    }
}

SparcFbGraphicsManager::~SparcFbGraphicsManager() {
    if (_blank_cursor != None && _native_x_display)
        XFreeCursor(_native_x_display, _blank_cursor);
    if (_native_colormap && _native_x_display)
        XFreeColormap(_native_x_display, _native_colormap);
    if (_native_x_display)
        XCloseDisplay(_native_x_display);
    if (_sparcfb_initialized) {
        sparc_fb_detach_window(&(*_sparcfb_ctx));
        sparc_fb_shutdown(&(*_sparcfb_ctx));
    }
    delete[] (_native_pixels);
    delete[] (_scaled_pixels);
    delete[] (_native_cursor_pixels);
    delete (sparc_fb_context *)_sparcfb_context_ptr;
}

void SparcFbGraphicsManager::setupNativeColormap() {
    /* Open our own X11 connection — SDL's sparcfb driver manages its own
     * Display internally and doesn't expose it via SDL_GetWindowWMInfo.
     * Using a separate connection is safe and avoids SDL coupling. */
    Display *display = XOpenDisplay(NULL);
    if (!display) {
        warning("sparcfb-gfx: cannot open X display");
        return;
    }

    int screen = DefaultScreen(display);
    Visual *visual = DefaultVisual(display, screen);
    Window root = RootWindow(display, screen);

    /* Find the topmost override_redirect window — that's our fullscreen window */
    Window x_window = None;
    {
        Window root_return, parent_return;
        Window *children = NULL;
        unsigned int num_children = 0;
        if (XQueryTree(display, root, &root_return, &parent_return, &children, &num_children)) {
            unsigned int child_index;
            for (child_index = 0; child_index < num_children; child_index++) {
                XWindowAttributes attrs;
                if (XGetWindowAttributes(display, children[child_index], &attrs)) {
                    if (attrs.override_redirect && attrs.map_state == IsViewable &&
                        attrs.width >= 1000 && attrs.height >= 800) {
                        x_window = children[child_index];
                    }
                }
            }
            if (children) XFree(children);
        }
    }

    if (x_window == None) {
        warning("sparcfb-gfx: cannot find fullscreen window");
        XCloseDisplay(display);
        return;
    }

    debug(1, "sparcfb-gfx: found fullscreen window 0x%lx", (unsigned long)x_window);

    /* Create private colormap with all 256 entries */
    _native_colormap = XCreateColormap(display, root, visual, AllocAll);
    XSetWindowColormap(display, x_window, _native_colormap);
    XInstallColormap(display, _native_colormap);

    /* Use raw framebuffer mode — write directly to /dev/fb mmap.
     * No DGA needed, no window attachment conflicts with SDL.
     * sparc_fb_init already mmapped the framebuffer memory. */

    /* Store display for later use (palette pushes, cursor) */
    _native_x_display = display;
    _native_x_window = x_window;

    /* Create blank cursor to hide CDE pointer */
    createBlankCursor();

    /* Grab pointer with blank cursor */
    XGrabPointer(display, x_window, 1,
        ButtonPressMask | ButtonReleaseMask | PointerMotionMask,
        GrabModeAsync, GrabModeAsync,
        x_window, _blank_cursor, CurrentTime);

    XFlush(display);
}

void SparcFbGraphicsManager::createBlankCursor() {
    Display *display = _native_x_display;
    Window x_window = _native_x_window;
    if (!display || x_window == None) return;
    Pixmap blank_pixmap;
    XColor dummy;

    memset(&dummy, 0, sizeof(dummy));
    blank_pixmap = XCreatePixmap(display, x_window, 1, 1, 1);
    _blank_cursor = XCreatePixmapCursor(display,
        blank_pixmap, blank_pixmap, &dummy, &dummy, 0, 0);
    XFreePixmap(display, blank_pixmap);
    XDefineCursor(display, x_window, _blank_cursor);
}

void SparcFbGraphicsManager::pushNativePalette() {
    if (!_native_colormap || !_native_x_display) return;

    Display *display = _native_x_display;
    XColor xcolors[256];
    int color_index;

    for (color_index = 0; color_index < 256; color_index++) {
        xcolors[color_index].pixel = color_index;
        xcolors[color_index].red   = _native_palette[color_index * 3 + 0] << 8;
        xcolors[color_index].green = _native_palette[color_index * 3 + 1] << 8;
        xcolors[color_index].blue  = _native_palette[color_index * 3 + 2] << 8;
        xcolors[color_index].flags = DoRed | DoGreen | DoBlue;
    }

    XStoreColors(display, _native_colormap, xcolors, 256);
    XInstallColormap(display, _native_colormap);
    XFlush(display);

    _native_palette_dirty = false;
}

/* ================================================================
 * initSize — switch to native 8-bit mode
 * ================================================================ */

void SparcFbGraphicsManager::initSize(uint width, uint height,
                                        const Graphics::PixelFormat *format) {
    /* Call parent first to set up SDL surfaces (needed for overlay/launcher) */
    SurfaceSdlGraphicsManager::initSize(width, height, format);

    if (!_sparcfb_initialized) return;

    /* Activate native mode.
     * Also set the SDL_SPARCFB_NATIVE hint so the SDL sparcfb driver
     * knows to stop blitting (it checks this in UpdateWindowFramebuffer). */
    _native_mode = true;
    SDL_SetHint("SDL_SPARCFB_NATIVE", "1");
    _native_width = width;
    _native_height = height;
    _native_pitch = (width + 7) & ~7;  /* 8-byte aligned for ldd/std */

    /* Allocate native shadow buffer */
    delete[] (_native_pixels);
    _native_pixels = new byte[_native_pitch * _native_height]();

    /* Set up lockScreen surface */
    _native_surface.init(_native_width, _native_height, _native_pitch,
                         _native_pixels, Graphics::PixelFormat::createFormatCLUT8());

    /* Calculate scaled dimensions */
    int fb_width = sparc_fb_fb_width(&(*_sparcfb_ctx));
    int fb_height = sparc_fb_fb_height(&(*_sparcfb_ctx));

    /* Auto-reduce scale if it exceeds FB */
    while (_scale_factor > 1 &&
           ((int)(width * _scale_factor) > fb_width ||
            (int)(height * _scale_factor) > fb_height))
        _scale_factor--;

    _scaled_width = _native_width * _scale_factor;
    _scaled_height = _native_height * _scale_factor;
    _scaled_pitch = (_scaled_width + 7) & ~7;

    /* Center on framebuffer */
    _fb_offset_x = (fb_width - _scaled_width) / 2;
    _fb_offset_y = (fb_height - _scaled_height) / 2;
    if (_fb_offset_x < 0) _fb_offset_x = 0;
    if (_fb_offset_y < 0) _fb_offset_y = 0;

    /* Allocate scaled output buffer */
    delete[] (_scaled_pixels);
    _scaled_pixels = new byte[_scaled_pitch * _scaled_height]();

    /* Set up colormap and DGA */
    setupNativeColormap();

    /* Push a default grayscale palette so the screen isn't all black
     * before the game sets its own palette via setPalette() */
    if (_native_x_display) {
        int default_index;
        for (default_index = 0; default_index < 256; default_index++) {
            _native_palette[default_index * 3 + 0] = default_index;
            _native_palette[default_index * 3 + 1] = default_index;
            _native_palette[default_index * 3 + 2] = default_index;
        }
        _native_palette_dirty = true;
        pushNativePalette();
    }

    warning("sparcfb-gfx: native mode %ux%u scale=%d -> %dx%d at (%d,%d)",
            width, height, _scale_factor,
            _scaled_width, _scaled_height, _fb_offset_x, _fb_offset_y);
}

/* ================================================================
 * Palette — push directly to X colormap
 * ================================================================ */

void SparcFbGraphicsManager::setPalette(const byte *colors, uint start, uint num) {
    /* Store locally and push to X colormap immediately */
    memcpy(_native_palette + start * 3, colors, num * 3);
    if (_native_mode && _native_x_display)
        pushNativePalette();

    /* Also update parent (for overlay rendering) */
    SurfaceSdlGraphicsManager::setPalette(colors, start, num);
}

void SparcFbGraphicsManager::grabPalette(byte *colors, uint start, uint num) const {
    memcpy(colors, _native_palette + start * 3, num * 3);
}

/* ================================================================
 * Screen rendering — direct 8-bit, no RGB565
 * ================================================================ */

void SparcFbGraphicsManager::copyRectToScreen(const void *buf, int pitch,
                                                int x, int y, int w, int h) {
    if (!_native_mode || !_native_pixels) {
        SurfaceSdlGraphicsManager::copyRectToScreen(buf, pitch, x, y, w, h);
        return;
    }

    const byte *src = (const byte *)buf;
    byte *dest = _native_pixels + y * _native_pitch + x;
    int row;

    for (row = 0; row < h; row++) {
        memcpy(dest, src, w);
        src += pitch;
        dest += _native_pitch;
    }
}

Graphics::Surface *SparcFbGraphicsManager::lockScreen() {
    if (_native_mode && _native_pixels)
        return &_native_surface;
    return SurfaceSdlGraphicsManager::lockScreen();
}

void SparcFbGraphicsManager::unlockScreen() {
    if (_native_mode)
        return;  /* native surface doesn't need unlock */
    SurfaceSdlGraphicsManager::unlockScreen();
}

void SparcFbGraphicsManager::fillScreen(uint32 col) {
    if (_native_mode && _native_pixels) {
        memset(_native_pixels, col, _native_pitch * _native_height);
        return;
    }
    SurfaceSdlGraphicsManager::fillScreen(col);
}

void SparcFbGraphicsManager::fillScreen(const Common::Rect &r, uint32 col) {
    if (_native_mode && _native_pixels) {
        int row;
        for (row = r.top; row < r.bottom && row < _native_height; row++)
            memset(_native_pixels + row * _native_pitch + r.left, col, r.width());
        return;
    }
    SurfaceSdlGraphicsManager::fillScreen(r, col);
}

/* ================================================================
 * updateScreen — the fast path
 * ================================================================ */

void SparcFbGraphicsManager::updateScreen() {
    if (!_native_mode || !_sparcfb_initialized) {
        /* Fall back to SDL path for launcher/overlay */
        SurfaceSdlGraphicsManager::updateScreen();
        return;
    }

    {
        static int update_count = 0;
        if (++update_count <= 5)
            warning("sparcfb-gfx: updateScreen #%d palette_dirty=%d", update_count, _native_palette_dirty);
    }

    /* Push palette if changed — instant, no pixel work */
    if (_native_palette_dirty)
        pushNativePalette();

    /* Scale + blit */
    scaleAndBlit();
}

void SparcFbGraphicsManager::internUpdateScreen() {
    if (_native_mode) {
        updateScreen();
        return;
    }
    SurfaceSdlGraphicsManager::internUpdateScreen();
}

void SparcFbGraphicsManager::scaleAndBlit() {
    if (!_native_pixels || !_scaled_pixels) return;

    int src_row, src_col, dup_row;
    int scale = _scale_factor;

    /* FPS counter */
    static int frame_count = 0;
    static struct timeval last_report;
    struct timeval frame_start, frame_end;

    gettimeofday(&frame_start, NULL);
    if (++frame_count == 1)
        gettimeofday(&last_report, NULL);

    /* Scale game pixels → scaled buffer.
     * This is pure 8-bit → 8-bit copy with pixel replication.
     * NO format conversion needed. */
    for (src_row = 0; src_row < _native_height; src_row++) {
        const byte *src_line = _native_pixels + src_row * _native_pitch;
        byte *dst_first = _scaled_pixels + (src_row * scale) * _scaled_pitch;

        if (scale == 3) {
            for (src_col = 0; src_col < _native_width; src_col++) {
                byte pixel = src_line[src_col];
                int base = src_col * 3;
                dst_first[base]     = pixel;
                dst_first[base + 1] = pixel;
                dst_first[base + 2] = pixel;
            }
        } else if (scale == 2) {
            int pair_count = _native_width >> 1;
            int pair_index;
            for (pair_index = 0; pair_index < pair_count; pair_index++) {
                byte pixel_a = src_line[pair_index * 2];
                byte pixel_b = src_line[pair_index * 2 + 1];
                ((unsigned int *)dst_first)[pair_index] =
                    (pixel_a << 24) | (pixel_a << 16) |
                    (pixel_b << 8)  | pixel_b;
            }
        } else if (scale == 1) {
            memcpy(dst_first, src_line, _native_width);
        } else {
            for (src_col = 0; src_col < _native_width; src_col++) {
                byte pixel = src_line[src_col];
                int dx;
                for (dx = 0; dx < scale; dx++)
                    dst_first[src_col * scale + dx] = pixel;
            }
        }

        for (dup_row = 1; dup_row < scale; dup_row++) {
            memcpy(_scaled_pixels + (src_row * scale + dup_row) * _scaled_pitch,
                   dst_first, _scaled_width);
        }
    }

    /* Composite cursor */
    compositeNativeCursor();

    /* Write directly to framebuffer memory via /dev/fb mmap.
     * No DGA, no X11 window — raw pixel writes to TCX framebuffer.
     * sparc_fb_ram_to_fb handles ldd/std optimized copy. */
    if (_sparcfb_initialized) {
        sparc_fb_ram_to_fb(&(*_sparcfb_ctx),
                           _fb_offset_x, _fb_offset_y,
                           _scaled_pixels, _scaled_pitch,
                           _scaled_width, _scaled_height);
    }

    /* FPS reporting */
    if ((frame_count % 100) == 0) {
        gettimeofday(&frame_end, NULL);
        long elapsed_us = (frame_end.tv_sec - last_report.tv_sec) * 1000000L
                        + (frame_end.tv_usec - last_report.tv_usec);
        if (elapsed_us > 0)
            debug(1, "sparcfb-gfx: %.1f fps (native 8-bit, scale=%d)\n",
                    100.0 * 1000000.0 / (double)elapsed_us, _scale_factor);
        last_report = frame_end;
    }
}

void SparcFbGraphicsManager::compositeNativeCursor() {
    if (!_native_cursor_visible || !_native_cursor_pixels || !_scaled_pixels)
        return;

    int scale = _scale_factor;
    int draw_x = (_native_mouse_x - _native_cursor_hotx) * scale;
    int draw_y = (_native_mouse_y - _native_cursor_hoty) * scale;
    int cursor_row, cursor_col;

    for (cursor_row = 0; cursor_row < _native_cursor_h; cursor_row++) {
        for (cursor_col = 0; cursor_col < _native_cursor_w; cursor_col++) {
            byte pixel = _native_cursor_pixels[cursor_row * _native_cursor_w + cursor_col];
            if ((uint32)pixel == _native_cursor_keycolor) continue;

            int base_x = draw_x + cursor_col * scale;
            int base_y = draw_y + cursor_row * scale;
            int sr, sc;

            for (sr = 0; sr < scale; sr++) {
                int dy = base_y + sr;
                if (dy < 0 || dy >= _scaled_height) continue;
                for (sc = 0; sc < scale; sc++) {
                    int dx = base_x + sc;
                    if (dx < 0 || dx >= _scaled_width) continue;
                    _scaled_pixels[dy * _scaled_pitch + dx] = pixel;
                }
            }
        }
    }
}

/* ================================================================
 * Mouse cursor
 * ================================================================ */

bool SparcFbGraphicsManager::showMouse(bool visible) {
    if (_native_mode) {
        bool was = _native_cursor_visible;
        _native_cursor_visible = visible;
        return was;
    }
    return SurfaceSdlGraphicsManager::showMouse(visible);
}

void SparcFbGraphicsManager::warpMouse(int x, int y) {
    if (_native_mode) {
        _native_mouse_x = x;
        _native_mouse_y = y;
        return;
    }
    SurfaceSdlGraphicsManager::warpMouse(x, y);
}

void SparcFbGraphicsManager::setMouseCursor(const void *buf, uint w, uint h,
                                              int hotspotX, int hotspotY,
                                              uint32 keycolor, bool dontScale,
                                              const Graphics::PixelFormat *format,
                                              const byte *mask) {
    /* Store for native compositing */
    delete[] (_native_cursor_pixels);
    _native_cursor_w = w;
    _native_cursor_h = h;
    _native_cursor_hotx = hotspotX;
    _native_cursor_hoty = hotspotY;
    _native_cursor_keycolor = keycolor;

    int cursor_size = w * h;
    _native_cursor_pixels = new byte[cursor_size];
    if (_native_cursor_pixels && buf)
        memcpy(_native_cursor_pixels, buf, cursor_size);

    /* Also update parent for overlay mode */
    SurfaceSdlGraphicsManager::setMouseCursor(buf, w, h, hotspotX, hotspotY,
                                                keycolor, dontScale, format, mask);
}
