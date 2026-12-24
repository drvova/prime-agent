package http

import "base:runtime"
import "core:encoding/base64"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "vendor:curl"

import "pa:scope"
import "pa:text"

/*
Sets the proxy and the trust that the session's own environment asks for. curl would read
the process's, which may be another's, so it is told even that there is none.
*/
@(private)
set_environment :: proc(easy: ^curl.CURL, url: string) {
	set :: curl.easy_setopt
	c_text :: proc(said: string) -> cstring {
		return strings.clone_to_cstring(said, context.temp_allocator)
	}
	proxy, exempt := proxy_for(url)
	set(easy, .PROXY, c_text(proxy))
	set(easy, .NOPROXY, c_text(exempt))

	// Whose certificates the system trusts is the same for the whole process.
	system_file := os.get_env("SSL_CERT_FILE", context.temp_allocator)
	if system_file != "" {
		set(easy, .CAINFO, c_text(system_file))
		set(easy, .PROXY_CAINFO, c_text(system_file))
	}
	if folder := os.get_env("SSL_CERT_DIR", context.temp_allocator); folder != "" {
		set(easy, .CAPATH, c_text(folder))
		set(easy, .PROXY_CAPATH, c_text(folder))
	}
	when ODIN_OS == .Windows {
		set(easy, .SSL_OPTIONS, curl.SSLOPT_NATIVE_CA)
		set(easy, .PROXY_SSL_OPTIONS, curl.SSLOPT_NATIVE_CA)
	}
	if extra := scope.variable("NODE_EXTRA_CA_CERTS", context.temp_allocator) or_else ""; extra != "" {
		if trusted := with_extra_trust(system_file, extra); trusted != "" {
			// It stays for the life of the process, so curl needs no copy.
			blob := curl.blob {
				data  = raw_data(trusted),
				len   = len(trusted),
				flags = curl.BLOB_NOCOPY,
			}
			set(easy, .CAINFO_BLOB, &blob)
			set(easy, .PROXY_CAINFO_BLOB, &blob)
		}
	}
}

// The proxy for the URL, "" for none, and the servers that are asked without it. Both are
// in `context.temp_allocator`.
@(private)
proxy_for :: proc(url: string) -> (proxy, exempt: string) {
	first_set :: proc(names: ..string) -> string {
		for name in names {
			if value, is_set := scope.variable(name, context.temp_allocator); is_set {
				return text.trim(value)
			}
		}
		return ""
	}
	if len(url) >= 6 && strings.equal_fold(url[:6], "https:") {
		proxy = first_set("HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy")
	} else {
		proxy = first_set("HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy")
	}
	return proxy, first_set("NO_PROXY", "no_proxy")
}

/*
The certificates of the system and those of the file `extra`, in one text that stays for
the life of the process: a session may name a file of its own, and few do. "" when `extra`
has none.
*/
@(private)
with_extra_trust :: proc(system_file, extra: string) -> string {
	@(static) mutex: sync.Mutex
	@(static) read: map[string]string
	sync.guard(&mutex)
	if trusted, is_read := read[extra]; is_read {
		return trusted
	}
	context.allocator = runtime.default_allocator()
	trusted := ""
	added, err := os.read_entire_file(extra, context.temp_allocator)
	certificates := whole_certificates(string(added))
	if err != nil || certificates == "" {
		log.warnf("NODE_EXTRA_CA_CERTS has no certificate to add: %s", extra)
	} else {
		file := system_file
		if file == "" {
			file = string(curl.version_info(curl.VERSION_NOW).cainfo)
		}
		system, _ := os.read_entire_file(file, context.temp_allocator)
		trusted = strings.concatenate({string(system), "\n", certificates})
	}
	if read == nil {
		read = make(map[string]string)
	}
	read[strings.clone(extra)] = trusted
	return trusted
}

// The file up to its first certificate that is none: curl would refuse them all for it.
@(private)
whole_certificates :: proc(file: string) -> string {
	BEGIN :: "-----BEGIN CERTIFICATE-----"
	END :: "-----END CERTIFICATE-----"
	whole := 0
	for {
		start := strings.index(file[whole:], BEGIN)
		if start < 0 {
			return file[:whole]
		}
		body := whole + start + len(BEGIN)
		length := strings.index(file[body:], END)
		if length < 0 || !is_certificate(file[body:][:length]) {
			return file[:whole]
		}
		whole = body + length + len(END)
	}
}

// Whether the text is base64 of one DER sequence, as long as it says it is.
@(private = "file")
is_certificate :: proc(body: string) -> bool {
	packed := make([dynamic]byte, 0, len(body), context.temp_allocator)
	for c in transmute([]byte)body {
		switch c {
		case ' ', '\t', '\r', '\n':
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '+', '/', '=':
			append(&packed, c)
		case:
			return false
		}
	}
	der, err := base64.decode(string(packed[:]), allocator = context.temp_allocator)
	if err != nil || len(der) < 4 || der[0] != 0x30 || der[1] != 0x82 {
		return false
	}
	return len(der) == 4 + int(der[2]) << 8 + int(der[3])
}
