package providers

import "core:fmt"
import "core:strings"

import "pa:scope"
import "pa:text"

/*
The base URL with its `{NAME}` placeholders filled from the environment: Cloudflare's
name the account and gateway of the user. What fills one becomes a part of the path, so
it may hold nothing that would change the URL's shape. `problem` never has the value.
*/
filled_base_url :: proc(base_url: string) -> (url: string, problem: string) {
	url = base_url
	for name in ([?]string{"CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_GATEWAY_ID"}) {
		placeholder := fmt.tprintf("{{%s}}", name)
		if !strings.contains(url, placeholder) {
			continue
		}
		value := text.trim(scope.variable(name, context.temp_allocator) or_else "")
		if value == "" {
			return "", fmt.aprintf("needs the %s environment variable to fill its base URL", name)
		}
		for c in transmute([]byte)value {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
			case:
				return "", fmt.aprintf("needs %s to hold only letters, digits, '-' and '_'", name)
			}
		}
		url, _ = strings.replace_all(url, placeholder, value)
	}
	return url, ""
}
