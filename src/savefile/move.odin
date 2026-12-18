package savefile

// Moving (renaming) a file or folder without ever replacing what has the new
// name: whether something is there is told by the move itself (MoveFileExW
// without MOVEFILE_REPLACE_EXISTING, renameat2's RENAME_NOREPLACE, renamex_np's
// RENAME_EXCL), so a file there that can't be looked at (a network error,
// access denied), or one that came meanwhile, is never lost. Renaming a file
// to its own name in another case works. Runs on any thread


Move_Error :: enum {
	None,
	Exists, // something has the new name
	Failed,
}
