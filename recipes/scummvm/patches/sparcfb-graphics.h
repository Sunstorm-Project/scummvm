/*
 * sparcfb-graphics.h — Native 8-bit graphics backend for SPARCstation 4
 *
 * Subclasses SurfaceSdlGraphicsManager, overriding the rendering path
 * to write 8-bit indexed pixels directly to the TCX framebuffer via
 * sparc_fb DGA.  Game's palette pushed directly to X colormap.
 *
 * The launcher and overlay still use the parent SDL path.
 * In-game rendering bypasses SDL's RGB565 surface entirely.
 *
 * Part of the Sunstorm Project
 */
#ifndef SPARCFB_GRAPHICS_H
#define SPARCFB_GRAPHICS_H

#include "backends/graphics/surfacesdl/surfacesdl-graphics.h"

/* Forward-declare X11 types to avoid pulling Xlib.h into every ScummVM
 * translation unit that includes this header. */
#ifndef _XLIB_H_
typedef struct _XDisplay Display;
typedef unsigned long Window;
typedef unsigned long Colormap;
typedef unsigned long Cursor;
#endif

/* Forward-declare sparc_fb context — full definition in the .cpp */
struct sparc_fb_context_tag;
typedef struct sparc_fb_context_tag sparc_fb_context_fwd;

class SparcFbGraphicsManager : public SurfaceSdlGraphicsManager {
public:
    SparcFbGraphicsManager(SdlEventSource *sdlEventSource, SdlWindow *window);
    virtual ~SparcFbGraphicsManager();

    /* Override the rendering hot path */
    void initSize(uint width, uint height, const Graphics::PixelFormat *format = NULL) override;
    void setPalette(const byte *colors, uint start, uint num) override;
    void copyRectToScreen(const void *buf, int pitch, int x, int y, int w, int h) override;
    Graphics::Surface *lockScreen() override;
    void unlockScreen() override;
    void fillScreen(uint32 col) override;
    void fillScreen(const Common::Rect &r, uint32 col) override;
    void updateScreen() override;

    /* Override mouse to fix coordinate transform */
    bool showMouse(bool visible) override;
    void warpMouse(int x, int y) override;
    void setMouseCursor(const void *buf, uint w, uint h,
                        int hotspotX, int hotspotY, uint32 keycolor,
                        bool dontScale = false,
                        const Graphics::PixelFormat *format = nullptr,
                        const byte *mask = nullptr) override;

    /* Override palette queries */
    void grabPalette(byte *colors, uint start, uint num) const override;

protected:
    /* Override the internal update to bypass SDL renderer */
    void internUpdateScreen() override;

private:
    /* sparc_fb context for direct DGA blit (opaque, allocated in .cpp) */
    void *_sparcfb_context_ptr;
    bool _sparcfb_initialized;

    /* Game shadow buffer — native 8-bit indexed */
    byte *_native_pixels;
    int _native_width;
    int _native_height;
    int _native_pitch;
    Graphics::Surface _native_surface;  /* for lockScreen */

    /* Scaled output buffer */
    byte *_scaled_pixels;
    int _scaled_width;
    int _scaled_height;
    int _scaled_pitch;
    int _scale_factor;

    /* Centering on physical FB */
    int _fb_offset_x;
    int _fb_offset_y;

    /* Direct palette — game's actual 256-color palette */
    byte _native_palette[256 * 3];
    bool _native_palette_dirty;

    /* X11 state — our own connection, independent of SDL */
    Display *_native_x_display;
    Window _native_x_window;
    Colormap _native_colormap;
    Cursor _blank_cursor;

    /* Track whether we're in native (game) or SDL (overlay/launcher) mode */
    bool _native_mode;

    /* Cursor state for native mode */
    byte *_native_cursor_pixels;
    int _native_cursor_w;
    int _native_cursor_h;
    int _native_cursor_hotx;
    int _native_cursor_hoty;
    uint32 _native_cursor_keycolor;
    bool _native_cursor_visible;

    /* Mouse position in game coords */
    int _native_mouse_x;
    int _native_mouse_y;

    /* Helpers */
    void setupNativeColormap();
    void pushNativePalette();
    void createBlankCursor();
    void scaleAndBlit();
    void compositeNativeCursor();
};

#endif /* SPARCFB_GRAPHICS_H */
