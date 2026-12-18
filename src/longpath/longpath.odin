package longpath

// Paths for the system's file calls. On Windows a path of MAX_PATH (260)
// characters or more fails unless it is in the long form (`\\?\C:\...`,
// `\\?\UNC\server\share\...`), or the process is long-path aware, which takes
// both typo's manifest and a machine policy (LongPathsEnabled) most machines
// don't set. core:os can't be relied on for it: it leaves paths as they are
// wherever the policy is set, manifest or not. So typo's file calls on Windows
// take their paths from here: `wide` for Win32's own calls, `utf8` for
// core:os's, which pass a long form on as it is. Elsewhere a path is used as
// it is
