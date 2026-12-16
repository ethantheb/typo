package gfx

// What gfx makes with the renderer: the text engine, with its glyph atlases and
// every text object drawn through it, and the box glyph atlases. All of it is
// dropped when the renderer's device is reset (a texture's contents are gone
// then) or before the renderer is replaced, and made again on the renderer, as
// at startup. Atlases fill again as glyphs are drawn


// Drops everything made with the renderer
renderer_release :: proc() {
	text_detach_renderer(&text_system)
	box_glyphs_destroy()
}


// Makes what renderer_release dropped on gfx.renderer. Returns false if the
// text engine couldn't be made
renderer_restore :: proc() -> bool {
	return text_attach_renderer(&text_system)
}
