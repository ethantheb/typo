package editor

import "core:math"
import "core:strings"

import clay "../vendor/clay-odin"
import sdl "../vendor/sdl3"
import ttf "../vendor/sdl3/ttf"

import "gfx"

// Translates Clay render commands into gfx draw calls. Clay coordinates are
// logical; everything is multiplied by `scale` to get pixels


render_clay_commands :: proc(commands: ^clay.ClayArray(clay.RenderCommand), scale: f32) {
	gfx.begin_frame()
	g.frame_clips = 0 // counted for the perf suite (see ROW_CLIP_BUDGET)
	carets_frame_begin()
	defer carets_frame_end()

	layer: Maybe(i16)
	for i in 0 ..< commands.length {
		cmd := clay.RenderCommandArray_Get(commands, i)
		b := scale_box(cmd.boundingBox, scale)

		// A layer drawn whole: a caret travelling into it goes over it all.
		// Clay sorts its roots by z, but what it emits closing an element (a
		// border, a clip's end) carries z 0: only a higher z starts a layer
		drawn, started := layer.?
		if !started || cmd.zIndex > drawn {
			if started do gfx.carets_layer_end()
			layer = cmd.zIndex
		}

		#partial switch cmd.commandType {
		case .Rectangle:
			data := cmd.renderData.rectangle
			radius := scale_radius(data.cornerRadius, scale)
			gfx.fill_rounded_rect(snap_box(b), radius, data.backgroundColor)

		case .Text:
			data := cmd.renderData.text
			s := string(data.stringContents.chars[:data.stringContents.length])
			font := gfx.text_get_font(&gfx.text_system, gfx.Font_Id(data.fontId), data.fontSize)
			if font == nil do continue

			text := gfx.text_get(&gfx.text_system, font, s)
			gfx.draw_text(text, math.round(b.x), math.round(b.y), data.textColor)
			if g.perf != nil do perf_text_drawn(s, cmd.boundingBox)

		case .Border:
			data := cmd.renderData.border
			radius := scale_radius(data.cornerRadius, scale)
			gfx.draw_border(snap_box(b), radius, data.width, data.color, scale)

		case .ScissorStart:
			g.frame_clips += 1
			gfx.push_clip({
				i32(math.round(b.x)),
				i32(math.round(b.y)),
				i32(math.round(b.width)),
				i32(math.round(b.height)),
			})

		case .ScissorEnd:
			gfx.pop_clip()

		case .OverlayColorStart:
			gfx.push_overlay(cmd.renderData.overlayColor.color)

		case .OverlayColorEnd:
			gfx.pop_overlay()

		case .Custom:
			data := cmd.renderData.custom
			if data.customData == nil do continue

			switch c in (^Custom_Data)(data.customData)^ {
			case gfx.Icon_Data:
				gfx.draw_icon(c, b)
			case ^Editor:
				draw_editor(c, b, scale)
			case ^Terminal:
				draw_terminal(c, b, scale)
			case Field_Draw:
				draw_text_field(c, b, scale)
			case ^Text_Area:
				draw_text_area(c, b, scale)
			case Diff_Draw:
				draw_diff_side(c, b, scale)
			case Caption_Glyph:
				draw_caption_glyph(c, b, scale)
			case Slider_Draw:
				draw_slider(c, b, scale)
			}

		case .Image:
			texture := (^sdl.Texture)(cmd.renderData.image.imageData)
			if texture == nil do continue

			dst := sdl.FRect{b.x, b.y, b.width, b.height}
			gfx.flush_text()
			_ = sdl.RenderTexture(gfx.renderer, texture, nil, &dst)
		}
	}
}


@(private = "file")
scale_box :: proc(b: clay.BoundingBox, s: f32) -> clay.BoundingBox {
	return {b.x * s, b.y * s, b.width * s, b.height * s}
}


// A shape's box on whole device pixels, each edge rounded: its straight edges
// are crisp and the smoothing of its corners lines up with them. Neighbors
// that touch still touch
@(private = "file")
snap_box :: proc(b: clay.BoundingBox) -> clay.BoundingBox {
	x := math.round(b.x)
	y := math.round(b.y)
	return {x, y, math.round(b.x + b.width) - x, math.round(b.y + b.height) - y}
}


// Corner radii in whole pixels, so a corner's curve meets the straight sides
// of a box on whole pixels at a pixel's edge
@(private = "file")
scale_radius :: proc(r: clay.CornerRadius, s: f32) -> clay.CornerRadius {
	return {
		math.round(r.topLeft * s),
		math.round(r.topRight * s),
		math.round(r.bottomLeft * s),
		math.round(r.bottomRight * s),
	}
}


// A text's width as Clay lays it out: Clay measures each word on its own
// (whole device pixels each, through measure_text) and adds the spaces
// between them; the widest of its lines
clay_text_width :: proc(s: string, font: gfx.Font_Id, size: u16) -> f32 {
	ts := &gfx.text_system
	f := gfx.text_get_font(ts, font, size)
	widest: f32
	lines := s

	// Without a text engine (unit tests): gfx's stand-in widths
	if f == nil {
		for line in strings.split_lines_iterator(&lines) {
			widest = max(widest, gfx.text_width(ts, font, size, line))
		}
		return widest
	}

	gfx.ensure_fallbacks(ts, f, s)
	space := device_width(f, font, size, " ")
	for line in strings.split_lines_iterator(&lines) {
		w: f32
		words := 0
		rest := line
		for word in strings.split_iterator(&rest, " ") {
			w += device_width(f, font, size, word)
			words += 1
		}
		w += f32(max(words - 1, 0)) * space
		widest = max(widest, w)
	}
	return widest
}


// A word's width (no spaces or line breaks in it) as clay_text_width measures
// it; cached, so text laid out every frame doesn't measure it again
clay_word_width :: proc(word: string, font: gfx.Font_Id, size: u16) -> f32 {
	ts := &gfx.text_system
	if font in gfx.CELL_FONTS {
		f := gfx.text_get_font(ts, font, size)
		if f != nil {
			gfx.ensure_fallbacks(ts, f, word)
			return device_width(f, font, size, word)
		}
	}
	return gfx.text_width(ts, font, size, word)
}


// A string's width as measure_text gives it
@(private = "file")
device_width :: proc(f: ^ttf.Font, font: gfx.Font_Id, size: u16, s: string) -> f32 {
	if len(s) == 0 do return 0
	if font in gfx.CELL_FONTS {
		return gfx.cell_text_width(&gfx.text_system, f, size, s) / gfx.scale
	}

	w, h: i32
	_ = ttf.GetStringSize(f, cstring(raw_data(s)), uint(len(s)), &w, &h)
	return f32(w) / gfx.scale
}


// Clay's text measurement, in logical units
measure_text :: proc "c" (
	text: clay.StringSlice,
	config: ^clay.TextElementConfig,
	user_data: rawptr,
) -> clay.Dimensions {
	context = g.ctx

	ts := &gfx.text_system
	font := gfx.text_get_font(ts, gfx.Font_Id(config.fontId), config.fontSize)
	if font == nil || text.length == 0 {
		return {0, f32(config.fontSize)}
	}
	gfx.ensure_fallbacks(ts, font, string(text.chars[:text.length]))

	w, h: i32
	_ = ttf.GetStringSize(font, cstring(text.chars), uint(text.length), &w, &h)
	width := f32(w)

	// A cell font's pieces sit side by side at their advance
	id := gfx.Font_Id(config.fontId)
	if id in gfx.CELL_FONTS {
		s := string(text.chars[:text.length])
		width = gfx.cell_text_width(ts, font, config.fontSize, s)
	}
	return {width / gfx.scale, f32(h) / gfx.scale}
}

