package editor

import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import sdl "../vendor/sdl3"
import "gfx"
import "mdview"

// The renderer's GPU device going away: a driver updated or crashing (TDR), a
// GPU switched off (a laptop's Eco mode), Remote Desktop. A present finds out:
// SDL's renderer makes a new device and sends SDL_EVENT_RENDER_DEVICE_RESET,
// every texture empty then, or SDL_EVENT_RENDER_DEVICE_LOST if it couldn't,
// the renderer unusable. Either way (and on SDL_EVENT_RENDER_TARGETS_RESET)
// the next frame first rebuilds everything made with the renderer as at
// startup, so it is drawn as by a fresh typo.
//
// A lost renderer is made again with its own driver, tried a few times a
// second for LOST_DRIVER_TIME (the GPU coming back), then with SDL's other
// drivers. While typo draws with another driver than the one it started with,
// a thread checks every PROBE_EVERY whether that one works again (Direct3D 11
// only), and typo goes back to it once it does: BACK_TRIES times at most, each
// failure doubling the wait

// Tries for a renderer while none can be made: at most this often, a frame
// apiece (SDL's callback rate meanwhile, in frames a second)
RETRY_EVERY :: 200 * time.Millisecond
@(private = "file")
RETRY_RATE :: "4"

// How long a lost renderer's driver is tried before SDL's others
LOST_DRIVER_TIME :: 10 * time.Second

// How often the driver typo started with is checked while it draws with another
PROBE_EVERY :: 5 * time.Second

// LOST_DRIVER_TIME and PROBE_EVERY as they are used: the perf suite, which
// waits them out, shortens them
render_device_waits := struct {
	lost_driver: time.Duration,
	probe_every: time.Duration,
}{LOST_DRIVER_TIME, PROBE_EVERY}

// Going back to that driver is tried this often before typo stays where it is
@(private = "file")
BACK_TRIES :: 3

// When a renderer is tried, and whether with the lost one's driver alone
Retry :: struct {
	alone:    time.Tick, // that driver alone until then (and once at least)
	next_try: time.Tick, // no renderer is tried before then
	tries:    int,       // since the renderer went
}

@(private = "file")
Device_Event :: enum u32 {
	None,
	Reset, // the renderer has a new device: its textures are empty
	Lost,  // the renderer is unusable
}

// What happened to the device since the last frame, the worst: a Device_Event
// (atomic)
@(private = "file")
device_event: u32

@(private = "file")
device: struct {
	wanted:      string, // the driver typo started with
	rebuilding:  bool,   // a rebuild not done yet: no renderer could be made
	driver:      string, // the driver of the renderer to make, tried alone at first
	retry:       Retry,
	fell_back:   bool,   // SDL's other drivers are tried
	going_back:  bool,   // the renderer was replaced for the driver typo started with
	back_failed: int,    // times that failed
}

// Checks whether the driver typo started with works again, while it draws with
// another
@(private = "file")
probe: struct {
	thread: ^thread.Thread,
	every:  time.Duration,
	stop:   bool, // (atomic)
	works:  bool, // (atomic)
}

// For the perf suite: rebuilds done and renderers tried
render_device_stats: struct {
	rebuilds: int,
	tries:    int,
}

// For the perf suite: renderers with these drivers fail until then, and the
// probe if the driver typo started with is one (static names; a tick's
// nanoseconds, atomic, stored after the names)
render_device_blocked: struct {
	drivers: []string,
	until:   i64,
}


// Watches for the renderer's device events. A watch sees them as they are sent,
// during the present that found out, so even a frame the window frame's size
// loop draws (no events are taken between those) rebuilds first
render_device_init :: proc() {
	device.wanted = strings.clone(string(sdl.GetRendererName(gfx.renderer)))
	_ = sdl.AddEventWatch(device_event_watch, nil)
}


render_device_destroy :: proc() {
	probe_stop()
	delete(device.wanted)
	delete(device.driver)
	device = {}
}


@(private = "file")
device_event_watch :: proc "c" (userdata: rawptr, event: ^sdl.Event) -> bool {
	#partial switch event.type {
	case .RENDER_TARGETS_RESET, .RENDER_DEVICE_RESET:
		none, reset := u32(Device_Event.None), u32(Device_Event.Reset)
		_, _ = sync.atomic_compare_exchange_strong(&device_event, none, reset)
	case .RENDER_DEVICE_LOST:
		sync.atomic_store(&device_event, u32(Device_Event.Lost))
	}
	return true
}


// Before anything draws: once the device was reset or lost, everything made
// with the renderer is made again (on a new renderer if it was lost), as when
// the driver typo started with works again. Returns false while no renderer
// can be made, tried again a few times a second
render_device_frame :: proc() -> bool {
	event := Device_Event(sync.atomic_exchange(&device_event, 0))
	going_back := probe_found()
	if event == .None && !going_back && !device.rebuilding {
		return true
	}

	// What was made with the renderer goes: its textures are empty, or it goes too
	if event != .None || going_back {
		if going_back {
			sdl.Log("%s works again; going back to it", cstr(device.wanted))
		} else {
			sdl.Log("The renderer's device was %s; rebuilding", event == .Lost ? "lost" : "reset")
		}
		gfx.renderer_release()
		mdview.images_release()
		device.rebuilding = true
	}
	if going_back {
		renderer_drop(device.wanted, 0)
		device.going_back = true
	} else if event == .Lost && gfx.renderer != nil {
		renderer_drop(string(sdl.GetRendererName(gfx.renderer)), render_device_waits.lost_driver)
	}

	// A renderer
	made := gfx.renderer == nil
	if made && !renderer_make() {
		_ = sdl.SetHint(sdl.HINT_MAIN_CALLBACK_RATE, RETRY_RATE)
		return false
	}

	// What goes with it. A new renderer's fonts open anew: anything measured
	// while there was none took stand-in sizes
	generation := gfx.text_system.generation
	if !gfx.renderer_restore() {
		renderer_drop(string(sdl.GetRendererName(gfx.renderer)), render_device_waits.lost_driver)
		_ = sdl.SetHint(sdl.HINT_MAIN_CALLBACK_RATE, RETRY_RATE)
		return false
	}
	if made do gfx.text_clear_caches(&gfx.text_system)
	if gfx.text_system.generation != generation do g.measure_stale = true

	device.rebuilding = false
	render_device_stats.rebuilds += 1
	log_renderer()
	if made do renderer_made()
	g.wake_frames = max(g.wake_frames, WAKE_FRAMES)
	return true
}


// Destroys the renderer, if any, for one made with `driver`: that driver alone
// for `alone` (once at least), then any of SDL's
@(private = "file")
renderer_drop :: proc(driver: string, alone: time.Duration) {
	driver := strings.clone(driver)
	delete(device.driver)
	device.driver = driver

	now := time.tick_now()
	device.retry = {alone = time.tick_add(now, alone), next_try = now}
	device.fell_back = false

	if gfx.renderer != nil {
		sdl.DestroyRenderer(gfx.renderer)
		gfx.renderer = nil
	}
}


// Whether a renderer is tried now: at most every RETRY_EVERY, however often
// frames come (input wakes them). And whether with the lost renderer's driver
// alone: until `alone`, and the first time
retry_step :: proc(r: ^Retry, now: time.Tick) -> (try: bool, alone: bool) {
	if time.tick_diff(now, r.next_try) > 0 do return false, false

	r.next_try = time.tick_add(now, RETRY_EVERY)
	alone = r.tries == 0 || time.tick_diff(now, r.alone) > 0
	r.tries += 1
	return true, alone
}


// Tries for a renderer, as retry_step says
@(private = "file")
renderer_make :: proc() -> bool {
	try, alone := retry_step(&device.retry, time.tick_now())
	if !try do return false

	render_device_stats.tries += 1

	// Its own driver, as the GPU may come back
	if alone {
		if device.retry.tries == 2 {
			sdl.Log("No %s renderer yet; trying again a few times a second", cstr(device.driver))
		}
		if render_device_is_blocked(device.driver) do return false
		return renderer_try(device.driver)
	}

	// Then SDL's others, in its order
	if !device.fell_back {
		sdl.Log("No %s renderer could be made; trying the others", cstr(device.driver))
		device.fell_back = true
	}
	others := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< sdl.GetNumRenderDrivers() {
		name := string(sdl.GetRenderDriver(i))
		if name != device.driver && !render_device_is_blocked(name) {
			append(&others, name)
		}
	}
	if len(others) == 0 do return false
	return renderer_try(strings.join(others[:], ",", context.temp_allocator))
}


// Makes a renderer with the first of `drivers` (names separated by commas) that
// works. SDL's OpenGL renderers make the native window anew on Windows, even
// when they fail, shown at the top: a background typo's window is hidden
// meanwhile and goes behind the others
@(private = "file")
renderer_try :: proc(drivers: string) -> bool {
	hide := g.background && g.window_shown && strings.contains(drivers, "opengl")
	if hide do _ = sdl.HideWindow(g.window)

	gfx.renderer = sdl.CreateRenderer(g.window, cstr(drivers))
	window_frame_follow()
	if hide do _ = sdl.ShowWindow(g.window)

	if gfx.renderer == nil do return false
	renderer_set_up()
	return true
}


// After a new renderer was made: unless it has the driver typo started with,
// the probe checks for that one, waiting twice as long after each time going
// back failed, BACK_TRIES times at most
@(private = "file")
renderer_made :: proc() {
	name := string(sdl.GetRendererName(gfx.renderer))
	going_back := device.going_back
	device.going_back = false

	if name == device.wanted {
		probe_stop()
		device.back_failed = 0
		return
	}
	if going_back {
		sdl.Log("Going back to %s failed", cstr(device.wanted))
		device.back_failed += 1
	}

	gave_up := device.back_failed >= BACK_TRIES
	if gave_up || !renderer_driver_probed(device.wanted) {
		sdl.Log("%s is used until typo restarts", cstr(name))
		return
	}
	sdl.Log("%s is used until %s works again", cstr(name), cstr(device.wanted))
	probe_start(render_device_waits.probe_every << uint(device.back_failed))
}


// Whether the perf suite has renderers with a driver fail
render_device_is_blocked :: proc(driver: string) -> bool {
	until := sync.atomic_load(&render_device_blocked.until)
	if until == 0 || time.tick_now()._nsec >= until {
		return false
	}
	return slice.contains(render_device_blocked.drivers, driver)
}


// --- The probe ---------------------------------------------------------------------

@(private = "file")
probe_start :: proc(every: time.Duration) {
	if probe.thread != nil do return

	probe.every = every
	sync.atomic_store(&probe.stop, false)
	sync.atomic_store(&probe.works, false)
	probe.thread = thread.create_and_start(probe_run)
}


@(private = "file")
probe_stop :: proc() {
	if probe.thread == nil do return

	sync.atomic_store(&probe.stop, true)
	thread.destroy(probe.thread)
	probe.thread = nil
}


// Whether the probe found the driver typo started with works again (then it
// has ended)
@(private = "file")
probe_found :: proc() -> bool {
	if probe.thread == nil || !sync.atomic_load(&probe.works) {
		return false
	}

	thread.destroy(probe.thread)
	probe.thread = nil
	return true
}


// The probe's thread: every probe.every, whether the driver works
@(private = "file")
probe_run :: proc() {
	for {
		// A step at a time, so that stopping doesn't wait
		start := time.tick_now()
		for time.tick_since(start) < probe.every {
			if sync.atomic_load(&probe.stop) do return
			time.sleep(100 * time.Millisecond)
		}

		if render_device_is_blocked(device.wanted) do continue
		if renderer_driver_works(device.wanted) do break
	}

	sync.atomic_store(&probe.works, true)
	wake_main_loop(nil)
}


// --- Logging -----------------------------------------------------------------------

// Logs the renderer in use, and the GPU it draws on where that is known
log_renderer :: proc() {
	name := sdl.GetRendererName(gfx.renderer)
	gpu := renderer_gpu()
	if gpu == "" {
		sdl.Log("Renderer: %s", name)
	} else {
		sdl.Log("Renderer: %s on %s", name, cstr(gpu))
	}
}


@(private = "file")
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}
