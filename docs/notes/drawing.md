# Drawing

The GPU device going away, and fonts.

- The GPU device can go (render_device.odin): a driver update or crash, a GPU switched
  off (a laptop's Eco mode), Remote Desktop. A present finds out; SDL makes a new
  device, its textures emptied, and sends `RENDER_DEVICE_RESET`, or `RENDER_DEVICE_LOST`
  when it can't (the renderer unusable). An event watch notes them as they are sent,
  and the next frame starts by rebuilding everything made with the renderer
  (`render_device_frame`: `gfx.renderer_release`/`renderer_restore`, the text engine
  with its text objects and atlases and the box glyph atlases; `mdview.images_release`),
  on a new renderer if it was lost: its own driver, tried at most every `RETRY_EVERY`
  (`retry_step`) for `LOST_DRIVER_TIME` (no frames meanwhile), then SDL's others.
  While another driver than the one typo started with draws, a thread checks every
  `PROBE_EVERY` whether that one works again (`renderer_driver_works`, Direct3D 11
  only) and typo goes back to it, `BACK_TRIES` times at most, each failure doubling
  the wait. Fonts follow the settings while no renderer is attached (`Text_System.ready`)
  and reopen on a new one. Anything new made with the renderer joins that path. The
  log names the renderer and its GPU (`log_renderer`).

- Fonts: three configurable families. The interface uses `.Body`/`.SemiBold`/`.Bold`
  (`ui_font`, default Instrument Sans Medium, `apply_ui_font`); editor and terminal
  `.Editor`/`.Editor_Bold` (`apply_editor_font`); rendered Markdown the `Md_*` ids
  (`apply_markdown_font`). Column width `editor_char_width` (whole device pixels: the
  editor font is laid out in cells, `gfx.CELL_FONTS`), row height `editor_line_height`.
  A caret's place in proportional text: `gfx.text_caret_x`/`text_caret_at`
  (`gfx.text_width` is the inked extent); `gfx.font_metrics` has the cap height for
  optical alignment. Text is subpixel (LCD) below 2x scale with ClearType, else
  grayscale; drawing anything but text outside gfx calls `gfx.flush_text` first.
- Fallback fonts (gfx/fallback.odin, for characters a font lacks) are opened by a
  thread, a set for each pixel size and fit that all fonts of that size share
  (`ts.fallback_sets`), asked for by `ensure_fallbacks` and attached by
  `gfx.fallbacks_frame` at a frame's start, which bumps `generation`. Until then the
  open set nearest in size stands in (a new display scale or smoothing keeps the
  sets of before for it, `fallbacks_keep`; the opener's thread closes them), or the
  characters are left blank (`without_missing`); code comparing what is drawn waits for
  `gfx.fallbacks_opening`. Text is measured through `gfx.string_pixels` (or
  `text_width`), which does both. FreeType allows no font closed while another thread
  opens one: open and close them with `open_with` and `close_font` only.
