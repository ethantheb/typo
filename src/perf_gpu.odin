package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import sdl "../vendor/sdl3"
import "gfx"
import stbi "vendor:stb/image"

// The renderer's device reset, then lost (render_device.odin), through SDL's
// own path: a test hint makes a present act as though the device had been
// removed, as when a GPU is switched off or its driver is updated
// (patches/sdl.patch). SDL releases every device resource and makes a new
// device (or, the second time, fails to); typo rebuilds what it made with the
// renderer (the second time the renderer too). With an editor and rendered
// Markdown showing (subpixel and gray text, fallback fonts, an emoji, icons,
// box glyphs, an image), the window must then be drawn exactly as before


// The hint (patches/sdl.patch): "1" the device is removed, "2" and can't be
// made again
@(private = "file")
TEST_HINT :: "SDL_RENDER_DIRECT3D11_TEST_DEVICE_REMOVED"

// The window is still once this many read-backs in a row matched, over at least
// this long: past the watcher's longest burst, as the files written show up in
// the tree
@(private = "file")
STILL_READS :: 5
@(private = "file")
STILL_TIME :: 1500 * time.Millisecond

// How long the window may take to hold still
@(private = "file")
STILL_LIMIT :: 15 * time.Second

@(private = "file")
GPU_TEXT :: `package gpu

// Box drawing joins across cells and rows
//   ┌───┬───┐  ▀▀▀  ▄▄▄
//   │ █ │ ░ │  ▌▐▌  ▒▒▓
//   └───┴───┘  ███  ▓▓▓
// Fallback fonts: → ✓ ≠ 漢字 🙂

main :: proc() {
	answer := 42 // the answer
	text := "a string"
}
`

@(private = "file")
GPU_MARKDOWN :: `# A heading

Some *emphasis*, **bold**, ` + "`code`" + ` and a [link](https://example.com).

- An item
- Another, with → ✓

![A picture](gpu.png)

| Name | Value |
| ---- | ----- |
| one  | 1     |
`

@(private = "file")
Gpu_Stage :: enum {
	Settling, // until the window holds still: how it looks before
	Rebuilt,  // the device went: until the window holds still again
}

@(private = "file")
Gpu_Check :: struct {
	stage:    Gpu_Stage,
	lost:     bool,      // the second round: the renderer can't recover
	before:   [][4]u8,   // owned: the window before the device went
	last:     [][4]u8,   // owned: the latest read-back
	still:    int,       // read-backs in a row that matched the one before
	changed:  time.Tick, // when a read-back last differed from the one before
	skip:     bool,      // the next read-back is of the frame the device went in
	since:    time.Tick, // when the stage began
	rebuilds: int,       // render_device_rebuilds before the device went
}

@(private = "file")
pg: Gpu_Check


@(private)
phase_gpu_device :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		if sdl.GetRendererName(gfx.renderer) != "direct3d11" {
			fmt.println("  (not Direct3D 11: SDL's device loss can't be tested)")
			return true
		}

		pg = {}
		open_gpu_files(p)
		begin_stage(.Settling)
		want_window(p)
		return false
	}

	switch pg.stage {
	case .Settling:
		if !window_still(p) {
			if time.tick_since(pg.since) < STILL_LIMIT do return false

			check(p, "the window holds still", false)
			return end_phase(p)
		}

		// The device goes in this frame's present
		pg.before = slice.clone(pg.last)
		pg.rebuilds = render_device_rebuilds
		_ = sdl.SetHint(TEST_HINT, pg.lost ? "2" : "1")
		begin_stage(.Rebuilt)
		pg.skip = true

	case .Rebuilt:
		// Rebuilt before this frame drew anything
		if pg.skip {
			name := pg.lost ? "a lost renderer is made again" : "a reset device is rebuilt"
			rebuilt := render_device_rebuilds == pg.rebuilds + 1
			check(p, name, rebuilt && gfx.renderer != nil && gfx.text_system.engine != nil)
		}

		still := window_still(p)
		if !still && time.tick_since(pg.since) < STILL_LIMIT {
			return false
		}

		// Drawn as before, pixel for pixel
		differ := 0
		if len(pg.last) == len(pg.before) {
			for px, i in pg.last {
				if px != pg.before[i] do differ += 1
			}
		} else {
			differ = len(pg.before)
		}
		result(p, "pixels drawn otherwise", f64(differ), "px")
		name := pg.lost ? "after a new renderer, as before" : "after a device reset, as before"
		check(p, name, still && differ == 0)
		if differ > 0 do save_gpu_frames(pg.lost)

		if pg.lost do return end_phase(p)

		// Then the device is lost for good
		pg.lost = true
		delete(pg.before)
		pg.before = nil
		begin_stage(.Settling)
	}
	return false
}


// A file with box glyphs and fallback characters, beside rendered Markdown
// with an image. In a folder of their own, deleted at the end, so later
// phases' tree has the rows it had
@(private = "file")
open_gpu_files :: proc(p: ^Perf) {
	_ = os.make_directory_all(gpu_path(p, ""))
	text_path := gpu_path(p, "gpu.odin")
	md_path := gpu_path(p, "gpu.md")
	_ = os.write_entire_file(text_path, transmute([]u8)string(GPU_TEXT))
	_ = os.write_entire_file(md_path, transmute([]u8)string(GPU_MARKDOWN))

	// A picture: a gradient with a diagonal
	W, H :: 96, 64
	pixels: [W * H][4]u8
	for y in 0 ..< H {
		for x in 0 ..< W {
			on_line := abs(x * H / W - y) < 2
			shade := [4]u8{u8(x * 2), u8(y * 3), 160, 255}
			pixels[y * W + x] = on_line ? [4]u8{255, 255, 255, 255} : shade
		}
	}
	png := strings.clone_to_cstring(gpu_path(p, "gpu.png"), context.temp_allocator)
	_ = stbi.write_png(png, W, H, 4, &pixels[0], W * 4)

	close_files()
	open_loaded(text_path)
	panes_open_file_beside(md_path)
	_ = pane_loaded(md_path)
}


// A path in the phase's folder (temp), or the folder itself
@(private = "file")
gpu_path :: proc(p: ^Perf, name: string) -> string {
	folder := path_in_dir(p, "gpu")
	if name == "" do return folder
	return fmt.tprintf("%s%c%s", folder, os.Path_Separator, name)
}


@(private = "file")
begin_stage :: proc(stage: Gpu_Stage) {
	pg.stage = stage
	pg.since = time.tick_now()
	pg.still = 0
	delete(pg.last)
	pg.last = nil
}


// Whether the window has looked the same in the last STILL_READS read-backs
// (the latest in pg.last) and for STILL_TIME, asking for the next one
@(private = "file")
window_still :: proc(p: ^Perf) -> bool {
	defer want_window(p)

	if pg.skip {
		pg.skip = false
		pg.changed = time.tick_now()
		return false
	}

	same := len(p.read_back) > 0 && slice.equal(p.read_back, pg.last) && !g.animating
	if same {
		pg.still += 1
	} else {
		pg.still = 0
		pg.changed = time.tick_now()
	}
	delete(pg.last)
	pg.last = slice.clone(p.read_back)
	return pg.still >= STILL_READS && time.tick_since(pg.changed) >= STILL_TIME
}


@(private = "file")
want_window :: proc(p: ^Perf) {
	want_frame(p, {0, 0, f32(g.window_w), f32(g.window_h)})
}


@(private = "file")
end_phase :: proc(p: ^Perf) -> bool {
	close_files()
	_ = os.remove_all(gpu_path(p, ""))
	delete(pg.before)
	delete(pg.last)
	pg = {}
	return true
}


// The window before and after, for a look at what differs (in the system's
// temp folder, as the suite's own is deleted)
@(private = "file")
save_gpu_frames :: proc(lost: bool) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	w, h := int(f32(g.window_w) * gfx.scale), int(f32(g.window_h) * gfx.scale)
	if w * h != len(pg.before) || w * h != len(pg.last) {
		return
	}

	kind := lost ? "lost" : "reset"
	frames := [2][][4]u8{pg.before, pg.last}
	for name, i in ([2]string{"before", "after"}) {
		path := fmt.tprintf("%s%ctypo-perf-gpu-%s-%s.png", tmp, os.Path_Separator, kind, name)
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		_ = stbi.write_png(cpath, i32(w), i32(h), 4, raw_data(frames[i]), i32(w * 4))
		fmt.printfln("  %s: %s", name, path)
	}
}
