//! Unified C ABI imports for wlroots 0.20, Wayland, libinput, xkbcommon,
//! Pixman, OpenGL ES 3/2, EGL, FreeType 2, libjpeg-turbo, and D-Bus.
//! Keeping every @cImport in one module prevents Zig from creating duplicate
//! opaque C struct types across compilation units.
pub const c = @cImport({
    @cDefine("WLR_USE_UNSTABLE", "1");
    @cDefine("EGL_NO_X11", "1");
    @cDefine("EGL_NO_PLATFORM_SPECIFIC_TYPES", "1");

    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
    @cInclude("linux/input-event-codes.h");

    @cInclude("wayland-server-core.h");
    @cInclude("pixman.h");
    @cInclude("xkbcommon/xkbcommon.h");
    @cInclude("libinput.h");

    @cInclude("EGL/egl.h");
    @cInclude("EGL/eglext.h");
    @cInclude("GLES2/gl2.h");
    @cInclude("GLES2/gl2ext.h");

    @cInclude("wlr/backend.h");
    @cInclude("wlr/backend/headless.h");
    @cInclude("wlr/backend/wayland.h");
    @cInclude("wlr/backend/libinput.h");
    @cInclude("wlr/backend/session.h");
    @cInclude("wlr/render/allocator.h");
    @cInclude("wlr/render/wlr_renderer.h");
    @cInclude("wlr/render/wlr_texture.h");
    @cInclude("wlr/render/pass.h");
    @cInclude("wlr/render/gles2.h");
    @cInclude("wlr/render/egl.h");
    @cInclude("wlr/render/swapchain.h");
    @cInclude("wlr/types/wlr_compositor.h");
    @cInclude("wlr/types/wlr_subcompositor.h");
    @cInclude("wlr/types/wlr_output.h");
    @cInclude("wlr/types/wlr_output_layout.h");
    @cInclude("wlr/types/wlr_xdg_shell.h");
    @cInclude("wlr/types/wlr_xdg_toplevel_tag_v1.h");
    @cInclude("wlr/types/wlr_xdg_decoration_v1.h");
    @cInclude("wlr/types/wlr_xdg_activation_v1.h");
    @cInclude("wlr/types/wlr_xdg_output_v1.h");
    @cInclude("wlr/types/wlr_layer_shell_v1.h");
    @cInclude("wlr/types/wlr_fractional_scale_v1.h");
    @cInclude("wlr/types/wlr_viewporter.h");
    @cInclude("wlr/types/wlr_linux_dmabuf_v1.h");
    @cInclude("wlr/types/wlr_linux_drm_syncobj_v1.h");
    @cInclude("wlr/types/wlr_presentation_time.h");
    @cInclude("wlr/types/wlr_screencopy_v1.h");
    @cInclude("wlr/types/wlr_ext_image_copy_capture_v1.h");
    @cInclude("wlr/types/wlr_ext_image_capture_source_v1.h");
    @cInclude("wlr/types/wlr_seat.h");
    @cInclude("wlr/types/wlr_keyboard.h");
    @cInclude("wlr/types/wlr_pointer.h");
    @cInclude("wlr/types/wlr_switch.h");
    @cInclude("wlr/types/wlr_cursor.h");
    @cInclude("wlr/types/wlr_xcursor_manager.h");
    @cInclude("wlr/types/wlr_cursor_shape_v1.h");
    @cInclude("wlr/types/wlr_data_device.h");
    @cInclude("wlr/types/wlr_data_control_v1.h");
    @cInclude("wlr/types/wlr_ext_data_control_v1.h");
    @cInclude("wlr/types/wlr_primary_selection_v1.h");
    @cInclude("wlr/types/wlr_virtual_keyboard_v1.h");
    @cInclude("wlr/types/wlr_virtual_pointer_v1.h");
    @cInclude("wlr/types/wlr_text_input_v3.h");
    @cInclude("wlr/types/wlr_session_lock_v1.h");
    @cInclude("wlr/types/wlr_single_pixel_buffer_v1.h");
    @cInclude("wlr/util/log.h");

    @cInclude("ft2build.h");
    @cInclude("freetype/freetype.h");

    @cInclude("stdio.h");
    @cInclude("jpeglib.h");

    @cInclude("dbus/dbus.h");
});
