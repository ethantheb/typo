package editor

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import sdl "../vendor/sdl3"
import "gfx"
import stbi "vendor:stb/image"

// The renderer's device going (render_device.odin), through SDL's own path: a
// test property makes a present act as though the device had been removed, as
// when a GPU is switched off or its driver is updated (patches/sdl.patch). SDL
// releases every device resource and makes a new device, or fails to; typo
// rebuilds what it made with the renderer, the renderer too if it was lost.
// With an editor and rendered Markdown showing (fallback fonts, an emoji,
// icons, box glyphs, an image), each round compares the window once it holds
// still again with how it was before, pixel for pixel:
// - the device reset, with the machine's antialiasing, then subpixel text forced
// - the renderer lost, made again at once
// - lost, with no Direct3D 11 renderer to be made for a while: tried again a few
//   times a second meanwhile
// - lost, with none for longer than its driver is tried: another driver draws,
//   and typo goes back to Direct3D 11 once that works again
// - the same with no Direct3D renderer at all: OpenGL draws, for which SDL makes
//   the native window anew, and typo's frame is set up on the new one (the
//   system's hit test, asked of typo's own window)


// The property (patches/sdl.patch): 1 the device is removed, 2 and can't be
// made again
@(private = "file")
TEST_PROPERTY :: "SDL.renderer.d3d11.test_device_removed"

// The drivers that fail in each round that blocks some (render_device_blocked)
@(private = "file")
BLOCK_D3D11 := [?]string{"direct3d11"}
@(private = "file")
BLOCK_DIRECT3D := [?]string{"direct3d11", "direct3d12", "direct3d"} // "direct3d": 9

// The window is still once this many read-backs in a row matched, over at least
// this long: the first time past the watcher's longest burst, as the files
// written show up in the tree, then long enough for an image decoded again
@(private = "file")
STILL_READS :: 5
@(private = "file")
STILL_TIME :: 1500 * time.Millisecond
@(private = "file")
STILL_AGAIN :: 600 * time.Millisecond

// How long a lost renderer's driver is tried, and how often the probe checks
// for it, in this phase: render_device_waits, shorter than the app's own, as
// the rounds that fall back wait them out (BLOCK_SHORT stays well under the
// first)
@(private = "file")
LOST_DRIVER_WAIT :: 4 * time.Second
@(private = "file")
PROBE_WAIT :: 1 * time.Second

// How long the window may take to hold still
@(private = "file")
STILL_LIMIT :: 15 * time.Second

// How long no Direct3D 11 renderer can be made in the round that waits for one
@(private = "file")
BLOCK_SHORT :: 2 * time.Second

// How long Direct3D 11 may take to draw again after the device went, in the
// round that falls back: it can't before LOST_DRIVER_WAIT, and the probe
// checks every PROBE_WAIT
@(private = "file")
BACK_LIMIT :: LOST_DRIVER_WAIT + 2 * PROBE_WAIT + 5 * time.Second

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
Gpu_Round :: enum {
	Reset,          // SDL makes a new device
	Reset_Subpixel, // the same, with subpixel text forced
	Lost,           // SDL can't: typo makes a new renderer, at once
	Lost_A_While,   // no Direct3D 11 renderer for BLOCK_SHORT
	Lost_Long,      // none for longer than LOST_DRIVER_WAIT: another driver, then back
	Lost_OpenGL,    // no Direct3D renderer at all: OpenGL, on a new native window
}

@(private = "file")
Gpu_Stage :: enum {
	Settling, // until the window holds still: how it looks before
	Gone,     // the step after the device went: rebuilt
	Rebuilt,  // until the window holds still again, then compared
	Fallback, // another driver draws: until the window holds still
	Back,     // until Direct3D 11 draws again
}

@(private = "file")
Gpu_Check :: struct {
	round:    Gpu_Round,
	stage:    Gpu_Stage,
	before:   [][4]u8,   // owned: the window before the device went
	last:     [][4]u8,   // owned: the latest read-back
	still:    int,       // read-backs in a row that matched the one before
	changed:  time.Tick, // when a read-back last differed from the one before
	skip:     bool,      // the next read-back is of the frame the device went in
	since:    time.Tick, // when the stage began
	gone:     time.Tick, // when the device went
	rebuilds: int,       // render_device_stats before the device went
	tries:    int,
	handle:   rawptr,    // the native window before
	settled:  bool,      // the window held still once: the files are in the tree
	setting:  gfx.Antialiasing, // the machine's, put back after the subpixel round
}

@(private = "file")
pg: Gpu_Check


@(private)
phase_gpu_device :: proc(p: ^Perf, frame: int) -> bool {
	if frame == 0 {
		if sdl.GetRendererName(gfx.renderer) != "direct3d11" {
			report_note("(not Direct3D 11: SDL's device loss can't be tested)")
			return true
		}

		pg = {}
		render_device_waits = {LOST_DRIVER_WAIT, PROBE_WAIT}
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
		pg.settled = true
		device_goes()

	case .Gone:
		// Rebuilt before this frame drew anything
		check_rebuilt(p)
		_ = window_still(p)
		falls_back := pg.round == .Lost_Long || pg.round == .Lost_OpenGL
		begin_stage(falls_back ? .Fallback : .Rebuilt)

	case .Rebuilt:
		still := window_still(p)
		if !still && time.tick_since(pg.since) < STILL_LIMIT {
			return false
		}

		// Drawn as before, pixel for pixel
		differ := pixels_differ()
		result(p, "pixels drawn otherwise", f64(differ), "px")
		check(p, COMPARED[pg.round], still && differ == 0)
		if differ > 0 do save_gpu_frames()

		return next_round(p)

	case .Fallback:
		still := window_still(p)
		if !still && time.tick_since(pg.since) < STILL_LIMIT {
			return false
		}

		// Another driver can draw otherwise (a software renderer's text is gray)
		result(p, "pixels another driver draws otherwise", f64(pixels_differ()), "px")
		begin_stage(.Back)

	case .Back:
		back := sdl.GetRendererName(gfx.renderer) == "direct3d11"
		if !back && time.tick_since(pg.gone) < BACK_LIMIT {
			return false
		}

		// Rebuilt again (the other driver may have reset meanwhile)
		rebuilt := render_device_stats.rebuilds >= pg.rebuilds + 2
		name := "Direct3D 11 draws again once it works"
		if pg.round == .Lost_OpenGL do name = "and from it too"
		check(p, name, back && rebuilt)
		sync.atomic_store(&render_device_blocked.until, 0)
		if !back do return end_phase(p)

		begin_stage(.Rebuilt)
	}
	return false
}


// Each round's check that the window is drawn as before
@(private = "file")
COMPARED := [Gpu_Round]string {
	.Reset          = "after a device reset, as before",
	.Reset_Subpixel = "with subpixel text, as before",
	.Lost           = "after a new renderer, as before",
	.Lost_A_While   = "after waiting for one, as before",
	.Lost_Long      = "back on Direct3D 11, as before",
	.Lost_OpenGL    = "back from it, as before",
}


// The device goes in this frame's present, after the read-back of how it was:
// recovered by SDL in the first rounds, else lost; in the last three some
// drivers' renderers can't be made for a while
@(private = "file")
device_goes :: proc() {
	pg.before = slice.clone(pg.last)
	pg.rebuilds = render_device_stats.rebuilds
	pg.tries = render_device_stats.tries
	pg.gone = time.tick_now()
	pg.handle = window_handle()

	block: time.Duration
	blocked := BLOCK_D3D11[:]
	#partial switch pg.round {
	case .Lost_A_While: block = BLOCK_SHORT
	case .Lost_Long:    block = LOST_DRIVER_WAIT + time.Second
	case .Lost_OpenGL:
		block = LOST_DRIVER_WAIT + time.Second
		blocked = BLOCK_DIRECT3D[:]
	}
	if block > 0 {
		until := time.tick_add(pg.gone, block)
		render_device_blocked.drivers = blocked
		sync.atomic_store(&render_device_blocked.until, until._nsec)
	}

	recovers := pg.round == .Reset || pg.round == .Reset_Subpixel
	props := sdl.GetRendererProperties(gfx.renderer)
	_ = sdl.SetNumberProperty(props, TEST_PROPERTY, recovers ? 1 : 2)

	begin_stage(.Gone)
	pg.skip = true
}


// What each round expects of the frame after the device went
@(private = "file")
check_rebuilt :: proc(p: ^Perf) {
	name := string(sdl.GetRendererName(gfx.renderer))
	rebuilt := render_device_stats.rebuilds == pg.rebuilds + 1
	drawing := gfx.renderer != nil && gfx.text_system.engine != nil
	same_driver := rebuilt && drawing && name == "direct3d11"

	switch pg.round {
	case .Reset:
		check(p, "a reset device is rebuilt", same_driver)

	case .Reset_Subpixel:
		check(p, "and with subpixel text", same_driver)

	case .Lost:
		check(p, "a lost renderer is made again", same_driver)

	case .Lost_A_While:
		// Tried a few times a second meanwhile, not every frame
		tries := render_device_stats.tries - pg.tries
		waited := time.tick_since(pg.gone) >= BLOCK_SHORT
		result(p, "renderers tried while none could be made", f64(tries), "", 12)
		check(p, "with none for a while, made once it can be", same_driver && waited && tries > 4)

	case .Lost_Long:
		report_note("(drawn with %s)", name)
		other := rebuilt && drawing && name != "direct3d11"
		check(p, "with none for longer, another driver draws", other)

	case .Lost_OpenGL:
		// SDL's OpenGL renderers make the native window anew (also on failing),
		// and the system's hit test there must be typo's frame's
		report_note("(drawn with %s)", name)
		direct3d := slice.contains(BLOCK_DIRECT3D[:], name)
		check(p, "with no Direct3D at all, another driver draws", rebuilt && drawing && !direct3d)
		check(p, "on a new native window", window_handle() != pg.handle)

		w, h := f32(g.window_w), f32(g.window_h)
		strip, strip_ok := frame_platform_hit({w / 2, TITLE_BAR_HEIGHT / 2})
		edge, edge_ok := frame_platform_hit({1, h / 2})
		answers := strip_ok && strip == .Caption && edge_ok && edge == .Left
		check(p, "which has typo's frame: the strip drags, the edge resizes", answers)
	}
}


@(private = "file")
next_round :: proc(p: ^Perf) -> bool {
	// The machine's antialiasing again after the subpixel round
	if pg.round == .Reset_Subpixel {
		gfx.text_set_antialiasing(&gfx.text_system, pg.setting)
		g.measure_stale = true
	}
	if pg.round == max(Gpu_Round) do return end_phase(p)

	pg.round = Gpu_Round(int(pg.round) + 1)
	delete(pg.before)
	pg.before = nil

	if pg.round == .Reset_Subpixel {
		pg.setting = gfx.text_system.antialiasing
		gfx.text_set_antialiasing(&gfx.text_system, .Subpixel)
		g.measure_stale = true
	}
	begin_stage(.Settling)
	return false
}


// The pixels of the latest read-back that differ from the window before
@(private = "file")
pixels_differ :: proc() -> int {
	if len(pg.last) != len(pg.before) do return len(pg.before)

	differ := 0
	for px, i in pg.last {
		if px != pg.before[i] do differ += 1
	}
	return differ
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

	busy := g.animating || gfx.fallbacks_opening(&gfx.text_system)
	same := !busy && len(p.read_back) > 0 && slice.equal(p.read_back, pg.last)
	if same {
		pg.still += 1
	} else {
		pg.still = 0
		pg.changed = time.tick_now()
	}
	delete(pg.last)
	pg.last = slice.clone(p.read_back)
	still_time := pg.settled ? STILL_AGAIN : STILL_TIME
	return pg.still >= STILL_READS && time.tick_since(pg.changed) >= still_time
}


@(private = "file")
want_window :: proc(p: ^Perf) {
	want_frame(p, {0, 0, f32(g.window_w), f32(g.window_h)})
}


@(private = "file")
end_phase :: proc(p: ^Perf) -> bool {
	sync.atomic_store(&render_device_blocked.until, 0)
	render_device_waits = {LOST_DRIVER_TIME, PROBE_EVERY}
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
save_gpu_frames :: proc() {
	tmp, _ := os.temp_directory(context.temp_allocator)
	w, h := int(f32(g.window_w) * gfx.scale), int(f32(g.window_h) * gfx.scale)
	if w * h != len(pg.before) || w * h != len(pg.last) {
		return
	}

	frames := [2][][4]u8{pg.before, pg.last}
	for name, i in ([2]string{"before", "after"}) {
		file := fmt.tprintf("typo-perf-gpu-%v-%s.png", pg.round, name)
		path := fmt.tprintf("%s%c%s", tmp, os.Path_Separator, file)
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		_ = stbi.write_png(cpath, i32(w), i32(h), 4, raw_data(frames[i]), 0) // 0: packed rows
		report_note("%s: %s", name, path)
	}
}
