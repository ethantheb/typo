package editor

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
// only), and typo goes back to it once it does

// Tries for a renderer while none can be made: at most this often, a frame
// apiece (SDL's callback rate meanwhile, in frames a second)
@(private = "file")
RETRY_EVERY :: 200 * time.Millisecond
@(private = "file")
RETRY_RATE :: "4"

// How long a lost renderer's driver is tried before SDL's others
LOST_DRIVER_TIME :: 10 * time.Second

// How often the driver typo started with is checked while it draws with another
PROBE_EVERY :: 5 * time.Second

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
	wanted:     string,    // the driver typo started with
	rebuilding: bool,      // a rebuild not done yet: no renderer could be made
	driver:     string,    // the driver of the renderer to make, tried alone at first
	alone:      time.Tick, // until then (and once at least)
	next_try:   time.Tick, // no renderer is tried before then
	tries:      int,       // since the renderer went
	fell_back:  bool,      // SDL's other drivers are tried
	going_back: bool,      // the renderer was replaced for the driver typo started with
	gave_up:    bool,      // that failed: no going back until typo restarts
}

// Checks whether the driver typo started with works again, while it draws with
// another
@(private = "file")
probe: struct {
	thread: ^thread.Thread,
	stop:   bool, // (atomic)
	works:  bool, // (atomic)
}

// For the perf suite: rebuilds done and renderers tried
render_device_stats: struct {
	rebuilds: int,
	tries:    int,
}

// For the perf suite: until when the driver typo started with fails, its
// renderers and the probe (a tick's nanoseconds, atomic)
render_device_blocked_until: i64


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
		renderer_drop(string(sdl.GetRendererName(gfx.renderer)), LOST_DRIVER_TIME)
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
		renderer_drop(string(sdl.GetRendererName(gfx.renderer)), LOST_DRIVER_TIME)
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
	device.alone = time.tick_add(now, alone)
	device.next_try = now
	device.tries = 0
	device.fell_back = false

	if gfx.renderer != nil {
		sdl.DestroyRenderer(gfx.renderer)
		gfx.renderer = nil
	}
}


// Tries for a renderer, at most every RETRY_EVERY
@(private = "file")
renderer_make :: proc() -> bool {
	now := time.tick_now()
	if time.tick_diff(now, device.next_try) > 0 do return false

	device.next_try = time.tick_add(now, RETRY_EVERY)
	alone := device.tries == 0 || time.tick_diff(now, device.alone) > 0
	device.tries += 1
	render_device_stats.tries += 1

	// Its own driver, as the GPU may come back
	if alone {
		if device.tries == 2 {
			sdl.Log("No %s renderer yet; trying again a few times a second", cstr(device.driver))
		}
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
		if name != device.driver do append(&others, name)
	}
	return renderer_try(strings.join(others[:], ",", context.temp_allocator))
}


// Makes a renderer with the first of `drivers` (names separated by commas) that
// works
@(private = "file")
renderer_try :: proc(drivers: string) -> bool {
	if drivers == device.wanted && render_device_blocked() {
		return false
	}

	gfx.renderer = sdl.CreateRenderer(g.window, cstr(drivers))
	if gfx.renderer == nil do return false

	renderer_set_up()
	return true
}


// After a new renderer was made: unless it has the driver typo started with,
// the probe checks for that one
@(private = "file")
renderer_made :: proc() {
	name := string(sdl.GetRendererName(gfx.renderer))
	going_back := device.going_back
	device.going_back = false

	if name == device.wanted {
		probe_stop()
		return
	}
	if going_back {
		sdl.Log("Going back to %s failed", cstr(device.wanted))
		device.gave_up = true
	}
	if device.gave_up || !renderer_driver_probed(device.wanted) {
		sdl.Log("%s is used until typo restarts", cstr(name))
		return
	}
	sdl.Log("%s is used until %s works again", cstr(name), cstr(device.wanted))
	probe_start()
}


// Whether the perf suite has the driver typo started with fail
render_device_blocked :: proc() -> bool {
	until := sync.atomic_load(&render_device_blocked_until)
	return until != 0 && time.tick_now()._nsec < until
}


// --- The probe ---------------------------------------------------------------------

@(private = "file")
probe_start :: proc() {
	if probe.thread != nil do return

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


// The probe's thread: every PROBE_EVERY, whether the driver works
@(private = "file")
probe_run :: proc() {
	for {
		// A step at a time, so that stopping doesn't wait
		start := time.tick_now()
		for time.tick_since(start) < PROBE_EVERY {
			if sync.atomic_load(&probe.stop) do return
			time.sleep(100 * time.Millisecond)
		}

		if render_device_blocked() do continue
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
