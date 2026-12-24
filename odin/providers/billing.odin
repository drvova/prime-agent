package providers

import "core:net"
import "core:strings"

import "pa:ai"

// What a call is authorized with.
Credential :: enum {
	None,
	Key,
	// A Claude subscription's token, given as a key (`sk-ant-oat...`).
	Subscription_Token,
	// A subscription's sign-in.
	Sign_In,
	// A sign-in that is exchanged for tokens, as a custom model may ask for.
	Token_Exchange,
}

@(private = "file")
Provider_Plan :: struct {
	provider: string,
	// The provider reports how much of the plan is used.
	quota:    bool,
}

@(private = "file", rodata)
SIGN_IN_PLANS := [?]Provider_Plan {
	{"anthropic", true},
	{"openai-codex", true},
	{"github-copilot", true},
	{"xai", false},
}

// Those that sell a plan for which there is a key.
@(private = "file", rodata)
KEY_PLANS := [?]Provider_Plan {
	{"xiaomi-token-plan-cn", false},
	{"xiaomi-token-plan-ams", false},
	{"xiaomi-token-plan-sgp", false},
	{"kimi-coding", false},
	{"opencode-go", false},
	{"synthetic", true},
}

/*
How a call is paid for. One to this machine or a private address is free, then a plan
goes before any price, and the price the provider itself reports before the catalog's.
`recorded_cost` is what the call was recorded to cost.
*/
billing_mode :: proc(
	provider, base_url: string,
	credential: Credential,
	cost: ai.Model_Cost,
	recorded_cost: f64,
) -> ai.Billing_Mode {
	if is_private_endpoint(base_url, credential) {
		return ai.Free{}
	}
	if credential == .Sign_In || credential == .Subscription_Token && provider == "anthropic" {
		for plan in SIGN_IN_PLANS {
			if plan.provider == provider {
				return ai.Plan{provider_quota = plan.quota}
			}
		}
	}
	for plan in KEY_PLANS {
		if plan.provider == provider {
			return ai.Plan{provider_quota = plan.quota}
		}
	}
	if provider == "zai" && strings.contains(base_url, "/api/coding/") {
		return ai.Plan{}
	}
	has_price := cost != {}
	if provider == "openrouter" || !has_price && recorded_cost > 0 {
		return ai.Pay_As_You_Go{source = .Provider_Reported}
	}
	if has_price {
		return ai.Pay_As_You_Go{source = .Catalog}
	}
	return ai.Unknown_Billing{}
}

// A name of the local network counts only without a credential: a gateway there may
// pass the call on to a provider that bills it.
@(private = "file")
is_private_endpoint :: proc(base_url: string, credential: Credential) -> bool {
	host := host_of(base_url)
	if host == "" {
		return false
	}
	if host[0] == '[' {
		address := net.parse_ip6_address(host[1:len(host) - 1]) or_return
		first := u16(address[0])
		// Unique local addresses are fc00::/7, link-local ones fe80::/10.
		return address == net.IP6_Loopback || address == {} || first & 0xfe00 == 0xfc00 || first & 0xffc0 == 0xfe80
	}
	if address, is_ip4 := net.parse_ip4_address(host); is_ip4 {
		switch {
		case address[0] == 127, address[0] == 10, address == {}:
			return true
		case address[0] == 172:
			return address[1] & 0xf0 == 16
		case address[0] == 192:
			return address[1] == 168
		case address[0] == 169:
			return address[1] == 254
		}
		return false
	}
	if host == "localhost" || strings.has_suffix(host, ".localhost") {
		return true
	}
	if credential != .None {
		return false
	}
	for suffix in ([?]string{".local", ".lan", ".internal", ".home.arpa"}) {
		if strings.has_suffix(host, suffix) {
			return true
		}
	}
	return !strings.contains(host, ".")
}

// In lower case, an IPv6 address with its brackets; "" when the URL names none.
@(private = "file")
host_of :: proc(url: string) -> string {
	_, _, rest := strings.partition(url, "://")
	if end := strings.index_any(rest, `/\?#`); end >= 0 {
		rest = rest[:end]
	}
	rest = rest[strings.last_index_byte(rest, '@') + 1:]
	end := strings.index_byte(rest, ']') + 1 if strings.has_prefix(rest, "[") else strings.index_byte(rest, ':')
	if end >= 0 {
		rest = rest[:end]
	}
	return strings.to_lower(rest, context.temp_allocator)
}
