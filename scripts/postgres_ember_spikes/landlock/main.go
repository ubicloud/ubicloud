// ember-landlock confines a program to the paths it is given, with
// Landlock, and then runs it. A spike: it replaces systemd's mount
// namespace sandboxing for the volume backend, whose setup serialises on
// the kernel's global mount lock.
//
//	ember-landlock --ro PATH... --rw PATH... -- PROGRAM ARGS...
package main

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

const (
	readFile = unix.LANDLOCK_ACCESS_FS_EXECUTE | unix.LANDLOCK_ACCESS_FS_READ_FILE
	readDir  = unix.LANDLOCK_ACCESS_FS_READ_DIR
	write    = unix.LANDLOCK_ACCESS_FS_WRITE_FILE | unix.LANDLOCK_ACCESS_FS_REMOVE_DIR |
		unix.LANDLOCK_ACCESS_FS_REMOVE_FILE | unix.LANDLOCK_ACCESS_FS_MAKE_CHAR |
		unix.LANDLOCK_ACCESS_FS_MAKE_DIR | unix.LANDLOCK_ACCESS_FS_MAKE_REG |
		unix.LANDLOCK_ACCESS_FS_MAKE_SOCK | unix.LANDLOCK_ACCESS_FS_MAKE_FIFO |
		unix.LANDLOCK_ACCESS_FS_MAKE_BLOCK | unix.LANDLOCK_ACCESS_FS_MAKE_SYM |
		unix.LANDLOCK_ACCESS_FS_REFER | unix.LANDLOCK_ACCESS_FS_TRUNCATE
)

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "ember-landlock: "+format+"\n", args...)
	os.Exit(1)
}

func main() {
	var ro, rw []string
	args := os.Args[1:]
	var list *[]string
	for len(args) > 0 && args[0] != "--" {
		switch args[0] {
		case "--ro":
			list = &ro
		case "--rw":
			list = &rw
		default:
			if list == nil {
				fail("expected --ro or --rw before %s", args[0])
			}
			*list = append(*list, args[0])
		}
		args = args[1:]
	}
	if len(args) < 2 {
		fail("usage: ember-landlock --ro PATH... --rw PATH... -- PROGRAM ARGS...")
	}
	command := args[1:]

	abi, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, 0, 0, unix.LANDLOCK_CREATE_RULESET_VERSION)
	if errno != 0 || abi < 3 {
		fail("Landlock ABI 3 or later is needed, have %d (%v)", abi, errno)
	}
	// Only the filesystem rights; the kernel takes the shorter struct.
	attr := struct{ handledAccessFs uint64 }{readFile | readDir | write}
	fd, _, errno := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET,
		uintptr(unsafe.Pointer(&attr)), unsafe.Sizeof(attr), 0)
	if errno != 0 {
		fail("create ruleset: %v", errno)
	}

	allow := func(path string, access uint64) {
		pathFd, err := unix.Open(path, unix.O_PATH|unix.O_CLOEXEC, 0)
		if err != nil {
			fail("open %s: %v", path, err)
		}
		defer unix.Close(pathFd)
		var st unix.Stat_t
		if err := unix.Fstat(pathFd, &st); err != nil {
			fail("stat %s: %v", path, err)
		}
		if st.Mode&unix.S_IFMT != unix.S_IFDIR {
			// Directory rights cannot be granted on a file.
			access &= readFile | unix.LANDLOCK_ACCESS_FS_WRITE_FILE | unix.LANDLOCK_ACCESS_FS_TRUNCATE
		}
		rule := unix.LandlockPathBeneathAttr{Allowed_access: access, Parent_fd: int32(pathFd)}
		_, _, errno := unix.Syscall6(unix.SYS_LANDLOCK_ADD_RULE, fd,
			unix.LANDLOCK_RULE_PATH_BENEATH, uintptr(unsafe.Pointer(&rule)), 0, 0, 0)
		if errno != 0 {
			fail("add rule for %s: %v", path, errno)
		}
	}
	for _, path := range ro {
		allow(path, readFile|readDir)
	}
	for _, path := range rw {
		allow(path, readFile|readDir|write)
	}

	if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
		fail("no_new_privs: %v", err)
	}
	if _, _, errno := unix.Syscall(unix.SYS_LANDLOCK_RESTRICT_SELF, fd, 0, 0); errno != 0 {
		fail("restrict self: %v", errno)
	}
	unix.Close(int(fd))
	if err := syscall.Exec(command[0], command, os.Environ()); err != nil {
		fail("exec %s: %v", command[0], err)
	}
}
