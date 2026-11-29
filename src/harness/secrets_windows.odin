#+build windows
package harness

// Windows keychain: generic credentials in Credential Manager, named
// "oi:<account>" (shown under Windows Credentials as oi:anthropic, ...).

import "core:strings"
import win "core:sys/windows"

@(private = "file")
CREDENTIALW :: struct {
	Flags:              u32,
	Type:               u32,
	TargetName:         win.wstring,
	Comment:            win.wstring,
	LastWritten:        win.FILETIME,
	CredentialBlobSize: u32,
	CredentialBlob:     [^]u8,
	Persist:            u32,
	AttributeCount:     u32,
	Attributes:         rawptr,
	TargetAlias:        win.wstring,
	UserName:           win.wstring,
}

@(private = "file")
CRED_TYPE_GENERIC :: 1
@(private = "file")
CRED_PERSIST_LOCAL_MACHINE :: 2

foreign import advapi32 "system:Advapi32.lib"

@(private = "file", default_calling_convention = "system")
foreign advapi32 {
	CredWriteW :: proc(cred: ^CREDENTIALW, flags: u32) -> win.BOOL ---
	CredReadW :: proc(target: win.wstring, type: u32, flags: u32, cred: ^^CREDENTIALW) -> win.BOOL ---
	CredDeleteW :: proc(target: win.wstring, type: u32, flags: u32) -> win.BOOL ---
	CredEnumerateW :: proc(filter: win.wstring, flags: u32, count: ^u32, creds: ^[^]^CREDENTIALW) -> win.BOOL ---
	CredFree :: proc(buffer: rawptr) ---
}

@(private = "file")
target :: proc(name: string) -> win.wstring {
	return win.utf8_to_wstring(strings.concatenate({"oi:", name}, context.temp_allocator))
}

win_keychain_get :: proc(name: string, allocator := context.allocator) -> (string, bool) {
	cred: ^CREDENTIALW
	if !CredReadW(target(name), CRED_TYPE_GENERIC, 0, &cred) do return "", false
	defer CredFree(cred)
	v := string(cred.CredentialBlob[:cred.CredentialBlobSize])
	if v == "" do return "", false
	return strings.clone(v, allocator), true
}

win_keychain_set :: proc(name, value: string) -> bool {
	cred := CREDENTIALW{
		Type               = CRED_TYPE_GENERIC,
		TargetName         = target(name),
		CredentialBlobSize = u32(len(value)),
		CredentialBlob     = raw_data(value),
		Persist            = CRED_PERSIST_LOCAL_MACHINE,
		UserName           = win.utf8_to_wstring(name),
	}
	return bool(CredWriteW(&cred, 0))
}

win_keychain_delete :: proc(name: string) -> bool {
	return bool(CredDeleteW(target(name), CRED_TYPE_GENERIC, 0))
}

win_keychain_accounts :: proc(allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, allocator)
	count: u32
	creds: [^]^CREDENTIALW
	if !CredEnumerateW(win.utf8_to_wstring("oi:*"), 0, &count, &creds) do return out
	defer CredFree(creds)
	for c in creds[:count] {
		t, err := win.wstring_to_utf8(c.TargetName, -1, context.temp_allocator)
		if err == nil && strings.has_prefix(t, "oi:") do append(&out, strings.clone(t[3:], allocator))
	}
	return out
}
