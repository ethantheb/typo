#+build !windows
package savefile


// Moves `from` to `to`, unless something has that name, for one of the programs
// that try at once: false for the others. A rename finds the file by its name as
// it moves it, so only one can
take :: proc(from, to: string) -> bool {
	err, _ := move(from, to)
	return err == .None
}
