#+build linux
package harness

// Linux Landlock LSM. Reads stay unrestricted; every write-class right is
// handled by the ruleset and granted only beneath the declared roots (plus
// /dev for terminals and /dev/null). With network off (ABI >= 4) every TCP
// bind/connect is denied. The helper also calls setsid() so the kernel can
// kill the whole process group on timeout.

import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"

LL_CREATE_RULESET_VERSION :: 1
LL_RULE_PATH_BENEATH      :: 1
LL_RULE_NET_PORT          :: 2

LL_FS_EXECUTE     :: u64(1) << 0
LL_FS_WRITE_FILE  :: u64(1) << 1
LL_FS_READ_FILE   :: u64(1) << 2
LL_FS_READ_DIR    :: u64(1) << 3
LL_FS_REMOVE_DIR  :: u64(1) << 4
LL_FS_REMOVE_FILE :: u64(1) << 5
LL_FS_MAKE_CHAR   :: u64(1) << 6
LL_FS_MAKE_DIR    :: u64(1) << 7
LL_FS_MAKE_REG    :: u64(1) << 8
LL_FS_MAKE_SOCK   :: u64(1) << 9
LL_FS_MAKE_FIFO   :: u64(1) << 10
LL_FS_MAKE_BLOCK  :: u64(1) << 11
LL_FS_MAKE_SYM    :: u64(1) << 12
LL_FS_REFER       :: u64(1) << 13 // ABI 2
LL_FS_TRUNCATE    :: u64(1) << 14 // ABI 3

LL_NET_BIND_TCP    :: u64(1) << 0 // ABI 4
LL_NET_CONNECT_TCP :: u64(1) << 1

Landlock_Ruleset_Attr :: struct {
	handled_access_fs:  u64,
	handled_access_net: u64,
}

Landlock_Path_Beneath_Attr :: struct #packed {
	allowed_access: u64,
	parent_fd:      i32,
}

PR_SET_NO_NEW_PRIVS :: 38

landlock_abi :: proc() -> int {
	r := linux.syscall(linux.SYS_landlock_create_ruleset, uintptr(0), uintptr(0), uintptr(LL_CREATE_RULESET_VERSION))
	return int(r) if int(r) > 0 else 0
}

sandbox_available :: proc() -> bool {
	return landlock_abi() >= 1
}

sandbox_describe :: proc() -> string {
	abi := landlock_abi()
	if abi == 0 do return "none (Landlock unavailable)"
	return fmt.tprintf("Landlock ABI v%d%s", abi, abi >= 4 ? " (fs + net)" : " (fs only)")
}

sandbox_apply_and_exec :: proc(pol: Sandbox_Policy, cmd: []string) -> string {
	posix.setsid()
	abi := landlock_abi()
	if abi == 0 {
		if pol.require do return "Landlock is not available and sandbox=require"
	} else {
		if err := landlock_restrict(pol, abi); err != "" {
			if pol.require do return err
			fmt.eprintfln("oi sandbox: warning: %s; continuing unconfined", err)
		}
	}
	argv := make([]cstring, len(cmd) + 1)
	for a, i in cmd do argv[i] = strings.clone_to_cstring(a)
	argv[len(cmd)] = nil
	posix.execvp(argv[0], raw_data(argv))
	return fmt.tprintf("exec %s failed: %s", cmd[0], posix.strerror(posix.errno()))
}

@(private)
landlock_restrict :: proc(pol: Sandbox_Policy, abi: int) -> string {
	write_rights := LL_FS_WRITE_FILE | LL_FS_REMOVE_DIR | LL_FS_REMOVE_FILE | LL_FS_MAKE_CHAR | LL_FS_MAKE_DIR |
		LL_FS_MAKE_REG | LL_FS_MAKE_SOCK | LL_FS_MAKE_FIFO | LL_FS_MAKE_BLOCK | LL_FS_MAKE_SYM
	if abi >= 2 do write_rights |= LL_FS_REFER
	if abi >= 3 do write_rights |= LL_FS_TRUNCATE

	attr := Landlock_Ruleset_Attr{handled_access_fs = write_rights}
	attr_size := size_of(u64) // ABI 1-3 only know handled_access_fs
	if abi >= 4 && !pol.network {
		attr.handled_access_net = LL_NET_BIND_TCP | LL_NET_CONNECT_TCP
		attr_size = size_of(Landlock_Ruleset_Attr)
	} else if abi >= 4 {
		attr_size = size_of(Landlock_Ruleset_Attr)
	}
	rfd := int(linux.syscall(linux.SYS_landlock_create_ruleset, uintptr(&attr), uintptr(attr_size), uintptr(0)))
	if rfd < 0 {
		return fmt.tprintf("landlock_create_ruleset: errno %d", -rfd)
	}
	defer linux.close(linux.Fd(rfd))

	add := proc(rfd: int, path: string, rights: u64) {
		cs := strings.clone_to_cstring(path, context.temp_allocator)
		fd := posix.open(cs, {.CLOEXEC})
		if fd < 0 do return
		defer posix.close(fd)
		pb := Landlock_Path_Beneath_Attr{allowed_access = rights, parent_fd = i32(fd)}
		linux.syscall(linux.SYS_landlock_add_rule, uintptr(rfd), uintptr(LL_RULE_PATH_BENEATH), uintptr(&pb), uintptr(0))
	}
	for root in pol.write_roots {
		add(rfd, root, write_rights)
	}
	// Terminals, /dev/null, /dev/shm.
	dev_rights := LL_FS_WRITE_FILE | (abi >= 3 ? LL_FS_TRUNCATE : 0)
	add(rfd, "/dev", dev_rights)
	add(rfd, "/dev/shm", write_rights)

	if linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != .NONE {
		return "prctl(PR_SET_NO_NEW_PRIVS) failed"
	}
	r := int(linux.syscall(linux.SYS_landlock_restrict_self, uintptr(rfd), uintptr(0)))
	if r < 0 {
		return fmt.tprintf("landlock_restrict_self: errno %d", -r)
	}
	return ""
}
