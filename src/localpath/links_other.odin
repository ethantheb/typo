#+build !windows
package localpath

// Elsewhere a link's target is the system's to follow: which mounts are
// another machine's (an automounted /net/host) isn't known here


// Whether the links on `full`'s way lead to this computer: always, here
links_stay_local :: proc(base, full: string) -> bool {
	return true
}
