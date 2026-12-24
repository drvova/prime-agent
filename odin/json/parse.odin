package json

import core_json "core:encoding/json"
import "core:strconv"

// Nesting past this is refused, before recursion can exhaust the stack.
MAX_DEPTH :: 128

Error :: core_json.Error

@(private = "file")
Parser :: struct {
	tokenizer: core_json.Tokenizer,
	token:     core_json.Token,
	depth:     int,
}

// Parse one strict JSON document. The tree is allocated in `context.allocator`
// and holds nothing of `text`.
parse :: proc(text: string) -> (value: Value, err: Error) {
	p := Parser {
		tokenizer = core_json.make_tokenizer(text, .JSON, parse_integers = true),
	}
	advance(&p) or_return
	value = parse_value(&p) or_return
	if p.token.kind != .EOF {
		return nil, .Unexpected_Token
	}
	return value, nil
}

@(private = "file")
advance :: proc(p: ^Parser) -> Error {
	token, err := core_json.get_token(&p.tokenizer)
	p.token = token
	if token.kind == .EOF {
		return nil
	}
	return err
}

@(private = "file")
take :: proc(p: ^Parser, kind: core_json.Token_Kind) -> Error {
	if p.token.kind == .EOF {
		return .EOF
	}
	if p.token.kind != kind {
		return .Unexpected_Token
	}
	return advance(p)
}

@(private = "file")
parse_value :: proc(p: ^Parser) -> (value: Value, err: Error) {
	token := p.token
	#partial switch token.kind {
	case .Open_Brace:
		return parse_object(p)
	case .Open_Bracket:
		return parse_array(p)
	case .EOF:
		return nil, .EOF
	case .Null:
		value = nil
	case .True:
		value = true
	case .False:
		value = false
	case .String:
		value = parse_string(token) or_return
	case .Integer, .Float:
		value = parse_number(token.text) or_return
	case:
		return nil, .Unexpected_Token
	}
	return value, advance(p)
}

@(private = "file")
parse_string :: proc(token: core_json.Token) -> (text: string, err: Error) {
	if !core_json.is_valid_string_literal(token.text, .JSON) {
		return "", .Invalid_String
	}
	// `unquote_string` reads half a surrogate pair as U+FFFD; the wire refuses it.
	high := false
	for i := 0; i < len(token.text); i += 1 {
		if token.text[i] != '\\' {
			if high {
				return "", .Invalid_String
			}
			continue
		}
		unit: uint
		if token.text[i + 1] == 'u' {
			unit, _ = strconv.parse_uint(token.text[i + 2:][:4], 16)
			i += 4
		}
		i += 1
		low := unit >= 0xdc00 && unit <= 0xdfff
		if low != high {
			return "", .Invalid_String
		}
		high = unit >= 0xd800 && unit <= 0xdbff
	}
	return core_json.unquote_string(token, .JSON)
}

@(private = "file")
parse_number :: proc(text: string) -> (value: Value, err: Error) {
	if !core_json.is_valid_number(text, .JSON) {
		return nil, .Invalid_Number
	}
	integral := true
	for c in text {
		if c == '.' || c == 'e' || c == 'E' {
			integral = false
		}
	}
	// `-0` has a sign only a float keeps.
	if integral && text != "-0" {
		if number, ok := strconv.parse_i64_of_base(text, 10); ok {
			return number, nil
		}
		if number, ok := strconv.parse_u64_of_base(text, 10); ok {
			return number, nil
		}
	}
	number, ok := strconv.parse_f64(text)
	if !ok || number - number != 0 {
		return nil, .Invalid_Number
	}
	return number, nil
}

@(private = "file")
enter :: proc(p: ^Parser) -> Error {
	p.depth += 1
	if p.depth >= MAX_DEPTH {
		return .Max_Depth_Exceeded
	}
	return advance(p)
}

@(private = "file")
parse_array :: proc(p: ^Parser) -> (value: Value, err: Error) {
	enter(p) or_return
	defer p.depth -= 1
	items: [dynamic]Value
	for p.token.kind != .Close_Bracket {
		if len(items) > 0 {
			take(p, .Comma) or_return
		}
		append(&items, parse_value(p) or_return)
	}
	return Array(items[:]), advance(p)
}

@(private = "file")
parse_object :: proc(p: ^Parser) -> (value: Value, err: Error) {
	enter(p) or_return
	defer p.depth -= 1
	members: [dynamic]Member
	for p.token.kind != .Close_Brace {
		if len(members) > 0 {
			take(p, .Comma) or_return
		}
		if p.token.kind != .String {
			return nil, p.token.kind == .EOF ? .EOF : .Expected_String_For_Object_Key
		}
		key := parse_string(p.token) or_return
		advance(p) or_return
		take(p, .Colon) or_return
		member := Member{key, parse_value(p) or_return}
		// A repeated key keeps its first place and its last value.
		repeated := false
		for &earlier in members {
			if earlier.key == key {
				earlier.value = member.value
				repeated = true
			}
		}
		if !repeated {
			append(&members, member)
		}
	}
	return Object(members[:]), advance(p)
}
