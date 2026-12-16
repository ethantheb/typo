package editor

import "core:sync"

import sdl "../vendor/sdl3"
import "gfx"
import "mdview"

// The renderer's GPU device going away: a driver updated or crashing (TDR), a
// GPU switched off (a laptop's Eco mode), Remote Desktop. A present finds out:
// SDL's renderer makes a new device and sends SDL_EVENT_RENDER_DEVICE_RESET,
// every texture empty then, or SDL_EVENT_RENDER_DEVICE_LOST if it couldn't,
// the renderer unusable. Either way (and on SDL_EVENT_RENDER_TARGETS_RESET)
// the next frame first rebuilds everything made with the renderer as at
// startup, on a new renderer if it was lost, so it is drawn as by a fresh typo

// How often a renderer is tried again while none can be made (a GPU coming
// back): frames a second, as SDL's callback rate
@(private = "file")
RENDERER_RETRY_RATE :: "4"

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

// A rebuild not done yet: no renderer could be made
@(private = "file")
rebuilding: bool

// Rebuilds done, for the perf suite's checks
render_device_rebuilds: int


// Watches for the renderer's device events. A watch sees them as they are sent,
// during the present that found out, so even a frame the window frame's size
// loop draws (no events are taken between those) rebuilds first
render_device_init :: proc() {
	_ = sdl.AddEventWatch(device_event_watch, nil)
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
// with the renderer is made again (on a new renderer if it was lost). Returns
// false while no renderer can be made, tried again a few times a second
render_device_frame :: proc() -> bool {
	event := Device_Event(sync.atomic_exchange(&device_event, 0))
	if event == .None && !rebuilding {
		return true
	}

	// What was made with the renderer goes: its textures are empty, or it goes too
	if event != .None {
		sdl.Log("The renderer's device was %s; rebuilding", event == .Lost ? "lost" : "reset")
		gfx.renderer_release()
		mdview.images_release()
		rebuilding = true
	}
	if event == .Lost && gfx.renderer != nil {
		sdl.DestroyRenderer(gfx.renderer)
		gfx.renderer = nil
	}

	// A renderer, as at startup
	if gfx.renderer == nil && !create_renderer(g.settings.renderer) {
		_ = sdl.SetHint(sdl.HINT_MAIN_CALLBACK_RATE, RENDERER_RETRY_RATE)
		return false
	}

	// What goes with it. Fonts rasterized again (for another renderer's blend
	// modes) measure anew
	generation := gfx.text_system.generation
	if !gfx.renderer_restore() {
		sdl.DestroyRenderer(gfx.renderer)
		gfx.renderer = nil
		_ = sdl.SetHint(sdl.HINT_MAIN_CALLBACK_RATE, RENDERER_RETRY_RATE)
		return false
	}
	if gfx.text_system.generation != generation do g.measure_stale = true

	rebuilding = false
	render_device_rebuilds += 1
	log_renderer()
	g.wake_frames = max(g.wake_frames, WAKE_FRAMES)
	return true
}


// Logs the renderer in use, and the GPU it draws on where that is known
log_renderer :: proc() {
	name := sdl.GetRendererName(gfx.renderer)
	gpu := renderer_gpu()
	if gpu == "" {
		sdl.Log("Renderer: %s", name)
	} else {
		sdl.Log("Renderer: %s on %.*s", name, i32(len(gpu)), raw_data(gpu))
	}
}
