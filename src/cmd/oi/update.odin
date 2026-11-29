package main

// Self-update from GitHub Releases. Every release carries one binary per
// platform, checksums.txt (sha256sum format) and latest.json ({"version"}).
// `oi update` installs the newest release now; interactive sessions also
// start a detached checker once a day that installs it for the next run, unless
// auto_update is false in config or OI_NO_UPDATE is set.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import h "../../harness"

RELEASES_URL :: #config(OI_RELEASES_URL, "https://github.com/egoist/oi/releases")

UPDATE_INTERVAL :: 24 * time.Hour

// The release asset for this platform, as named by the release workflow.
asset_name :: proc() -> string {
	os_name := "linux"
	when ODIN_OS == .Darwin do os_name = "darwin"
	when ODIN_OS == .Windows do os_name = "windows"
	arch := "x64"
	when ODIN_ARCH == .arm64 do arch = "arm64"
	return fmt.tprintf("oi-%s-%s%s", os_name, arch, ".exe" when ODIN_OS == .Windows else "")
}

releases_url :: proc() -> string {
	if v := os.get_env("OI_RELEASES_URL", context.temp_allocator); v != "" do return strings.trim_right(v, "/")
	return RELEASES_URL
}

// Numeric comparison of dotted versions; a leading "v" and any "-suffix" are ignored.
version_newer :: proc(a, b: string) -> bool {
	parts :: proc(v: string) -> [3]int {
		s := strings.trim_prefix(v, "v")
		if i := strings.index_any(s, "-+"); i >= 0 do s = s[:i]
		out: [3]int
		for p, i in strings.split(s, ".", context.temp_allocator) {
			if i >= 3 do break
			out[i], _ = strconv.parse_int(p)
		}
		return out
	}
	pa, pb := parts(a), parts(b)
	for i in 0 ..< 3 do if pa[i] != pb[i] do return pa[i] > pb[i]
	return false
}

latest_version :: proc() -> (string, string) {
	body, err := h.http_get(nil, fmt.tprintf("%s/latest/download/latest.json", releases_url()), 15)
	if err != "" do return "", err
	v, ok := h.parse_json(body)
	ver := h.obj_str(v, "version") if ok else ""
	if ver == "" do return "", "latest.json has no version"
	return strings.trim_prefix(ver, "v"), ""
}

// Downloads release `ver`, checks its sha256 against checksums.txt and
// replaces the running binary. The new binary takes effect on the next run.
install_version :: proc(ver: string) -> string {
	exe, perr := os.get_executable_path(context.temp_allocator)
	if perr != nil do return "cannot find the running binary"
	base := fmt.tprintf("%s/download/v%s", releases_url(), ver)
	name := asset_name()
	sums, err := h.http_get(nil, fmt.tprintf("%s/checksums.txt", base), 30)
	if err != "" do return err
	want := ""
	for line in strings.split_lines(sums, context.temp_allocator) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) == 2 && strings.trim_prefix(f[1], "*") == name do want = strings.to_lower(f[0], context.temp_allocator)
	}
	if want == "" do return fmt.tprintf("release v%s has no %s", ver, name)
	bin, derr := h.http_get(nil, fmt.tprintf("%s/%s", base, name), 300)
	if derr != "" do return derr
	got := string(hex.encode(hash.hash_string(.SHA256, bin, context.temp_allocator), context.temp_allocator))
	if got != want do return fmt.tprintf("%s: checksum mismatch, not installed", name)

	tmp := fmt.tprintf("%s.new", exe)
	if e := os.write_entire_file(tmp, transmute([]u8)bin, os.Permissions_Default_File + {.Execute_User, .Execute_Group, .Execute_Other}); e != nil {
		return fmt.tprintf("cannot write %s (%v); reinstall with the install script, or with sudo if it lives in a system directory", tmp, e)
	}
	when ODIN_OS == .Windows {
		// A running .exe cannot be replaced, but it can be renamed out of the way.
		old := fmt.tprintf("%s.old", exe)
		os.remove(old)
		if e := os.rename(exe, old); e != nil {
			os.remove(tmp)
			return fmt.tprintf("cannot move %s aside: %v", exe, e)
		}
	}
	if e := os.rename(tmp, exe); e != nil {
		os.remove(tmp)
		return fmt.tprintf("cannot replace %s: %v", exe, e)
	}
	return ""
}

// The binary a Windows update moved aside, deleted once it no longer runs.
update_cleanup :: proc() {
	when ODIN_OS == .Windows {
		if exe, err := os.get_executable_path(context.temp_allocator); err == nil {
			os.remove(fmt.tprintf("%s.old", exe))
		}
	}
}

cmd_update :: proc(rest: []string) -> int {
	check := len(rest) > 0 && rest[0] == "--check"
	latest, err := latest_version()
	if err != "" {
		fmt.eprintln("oi update:", err)
		return 1
	}
	if VERSION == "dev" {
		fmt.printfln("oi %s is a local build; the latest release is %s. Install releases with the install script (see README).", VERSION, latest)
		return 0
	}
	if !version_newer(latest, VERSION) {
		fmt.printfln("oi %s is up to date", VERSION)
		return 0
	}
	if check {
		fmt.printfln("oi %s is available (this is %s); run: oi update", latest, VERSION)
		return 0
	}
	fmt.eprintfln("updating oi %s → %s …", VERSION, latest)
	if e := install_version(latest); e != "" {
		fmt.eprintln("oi update:", e)
		return 1
	}
	fmt.printfln("oi updated to %s", latest)
	return 0
}

// ---- background updates -------------------------------------------------------------

// Starts the once-a-day check for an interactive session as a detached
// `oi __update <data dir>` process, so quitting oi, Ctrl+C or closing the
// terminal never interrupts a download or the binary swap.
update_in_background :: proc(cfg: ^h.Config) {
	if VERSION == "dev" || !cfg.auto_update || os.get_env("OI_NO_UPDATE", context.temp_allocator) != "" do return
	stamp := h.pjoin({cfg.data_dir, "update-check"}, context.temp_allocator)
	if fi, err := os.stat(stamp, context.temp_allocator); err == nil && time.since(fi.modification_time) < UPDATE_INTERVAL do return
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil do return
	// Stamped before the child starts, so sessions opened meanwhile do not
	// start a second check; the child removes the stamp if the check fails.
	os.make_directory_all(cfg.data_dir)
	if os.write_entire_file(stamp, transmute([]u8)string(VERSION)) != nil do return
	// nil stdio: the child gets the null device, not this session's terminal
	if _, e := os.process_start(os.Process_Desc{command = {exe, "__update", cfg.data_dir}}); e != nil do os.remove(stamp)
}

// Entry point of the detached checker. A finished update or a failure leaves
// a note in <data dir>/update-note for the next session to show.
update_main :: proc(args: []string) -> int {
	if len(args) != 1 do return 2
	detach_from_terminal()
	data_dir := args[0]
	latest, err := latest_version()
	if err != "" {
		os.remove(h.pjoin({data_dir, "update-check"}, context.temp_allocator)) // retry next session
		return 1
	}
	if !version_newer(latest, VERSION) do return 0
	note := fmt.tprintf("oi updated to %s; it takes effect next time you start oi", latest)
	if e := install_version(latest); e != "" do note = fmt.tprintf("oi %s is available, but updating failed: %s", latest, e)
	_ = os.write_entire_file(h.pjoin({data_dir, "update-note"}, context.temp_allocator), transmute([]u8)note)
	return 0
}

// Shows, once, what the last background update did.
update_report :: proc(cfg: ^h.Config) {
	path := h.pjoin({cfg.data_dir, "update-note"}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	os.remove(path)
	if len(data) > 0 do fmt.eprintfln("\x1b[2m%s\x1b[0m", string(data))
}
