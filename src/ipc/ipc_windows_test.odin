#+build windows
package ipc

import "core:os"
import "core:slice"
import "core:strings"
import win "core:sys/windows"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"


@(private = "file")
SE_KERNEL_OBJECT :: 6

@(private = "file")
DACL_SECURITY_INFORMATION :: 0x4

foreign import advapi32_test "system:Advapi32.lib"

@(private = "file", default_calling_convention = "system")
foreign advapi32_test {
	GetSecurityInfo :: proc(
		handle: win.HANDLE,
		ObjectType: i32,
		SecurityInfo: win.DWORD,
		ppsidOwner, ppsidGroup: ^rawptr,
		ppDacl, ppSacl: ^rawptr,
		ppSecurityDescriptor: ^rawptr,
	) -> win.DWORD ---
	ConvertSecurityDescriptorToStringSecurityDescriptorW :: proc(
		SecurityDescriptor: rawptr,
		RequestedStringSDRevision: win.DWORD,
		SecurityInformation: win.DWORD,
		StringSecurityDescriptor: ^win.LPWSTR,
		StringSecurityDescriptorLen: ^win.ULONG,
	) -> win.BOOL ---
}


// A process is a window's while it listens
@(test)
test_window_processes :: proc(t: ^testing.T) {
	s: Server
	testing.expect(t, server_start(&s, nil, nil))
	defer server_stop(&s)

	pids, ok := window_processes()
	testing.expect(t, ok)
	testing.expectf(t, slice.contains(pids, os.get_pid()), "not this one: %v", pids)
	testing.expect(t, !slice.contains(pids, 4), "the system process is no window")
	free_all(context.temp_allocator)
}


// The pipe's DACL, read back from the pipe: one entry, for the current user,
// none inherited (the default one lets everyone and anonymous read)
@(test)
test_pipe_only_for_user :: proc(t: ^testing.T) {
	s: Server
	testing.expect(t, server_start(&s, nil, nil))
	defer server_stop(&s)

	descriptor: rawptr
	dacl: rawptr
	err := GetSecurityInfo(
		s.pipe,
		SE_KERNEL_OBJECT,
		DACL_SECURITY_INFORMATION,
		nil,
		nil,
		&dacl,
		nil,
		&descriptor,
	)
	testing.expect_value(t, err, 0)
	defer win.LocalFree(descriptor)

	wide: win.LPWSTR
	converted := ConvertSecurityDescriptorToStringSecurityDescriptorW(
		descriptor,
		1,
		DACL_SECURITY_INFORMATION,
		&wide,
		nil,
	)
	testing.expect(t, bool(converted))
	defer win.LocalFree(wide)
	sddl, _ := win.wstring_to_utf8(win.wstring(wide), -1, context.temp_allocator)

	testing.expectf(t, strings.has_prefix(sddl, "D:P("), "not protected: %s", sddl)
	testing.expectf(t, strings.count(sddl, "(") == 1, "more than one entry: %s", sddl)
	testing.expectf(t, strings.contains(sddl, ";;;S-1-5-"), "not a user's SID: %s", sddl)
}


// A client that connects and leaves before the server waits for it, and an
// instance that can't be waited on, don't end the server: the next client is
// answered
@(test)
test_server_outlives_failed_waits :: proc(t: ^testing.T) {
	Case :: enum {
		Client_Left,
		Broken_Instance,
	}
	for c in Case {
		s := Server{handler = accept_all, allocator = context.allocator}
		if !testing.expect(t, listen(&s), "no pipe could be made") do return

		// Before the server's thread waits on the first instance
		switch c {
		case .Client_Left:
			gone, connected := connect(s.endpoint)
			testing.expect(t, connected, "the first client didn't connect")
			conn_close(&gone)
		case .Broken_Instance:
			win.CloseHandle(s.pipe)
			s.pipe = win.CreateEventW(nil, true, false, nil) // not a pipe
		}
		s.thread = thread.create_and_start_with_poly_data(&s, serve_in_test)

		// Its endpoint is back at once, or after the first wait
		reply: Reply
		err := Send_Error.Not_Running
		for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
			reply, err = send(s.endpoint, {command = .Open, paths = {`C:\a.txt`}})
			if err != .Not_Running do break
			time.sleep(10 * time.Millisecond)
		}
		testing.expectf(t, err == .None && reply.ok, "%v: %v", c, err)
		server_stop(&s)
	}
}


// While no more instances of the pipe can be made, its last one stays: each
// client is turned away rather than finding nothing there, and the server
// still stops at once, waiting to try again
@(test)
test_server_keeps_its_last_instance :: proc(t: ^testing.T) {
	s := Server{handler = accept_all, allocator = context.allocator}
	if !testing.expect(t, listen(&s), "no pipe could be made") do return

	// A name no pipe can have, for the instances to come
	name := s.name
	s.name = win.utf8_to_wstring(`C:\not-a-pipe`, context.temp_allocator)
	s.thread = thread.create_and_start_with_poly_data(&s, serve_in_test)

	for i in 0 ..< 4 {
		_, err := send(s.endpoint, {command = .Open, paths = {`C:\a.txt`}})
		testing.expectf(t, err == .Failed, "client %d: %v", i, err)
	}

	start := time.tick_now()
	sync.atomic_store(&s.stopping, true)
	wake_server(&s)
	thread.join(s.thread)
	took := time.tick_since(start)
	testing.expectf(t, took < 250 * time.Millisecond, "stopping took %v", took)
	s.name = name
	server_stop(&s)
}


@(private = "file")
accept_all :: proc(req: Request, userdata: rawptr) -> Reply {
	return {ok = true}
}


// The server's thread, as server_start runs it
@(private = "file")
serve_in_test :: proc(s: ^Server) {
	context.allocator = s.allocator
	serve(s)
}
