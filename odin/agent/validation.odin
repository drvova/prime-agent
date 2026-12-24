package agent

import "core:fmt"
import "core:strconv"
import "core:strings"

import "pa:json"

// A call's arguments as the tool's schema wants them: strings, numbers and
// booleans are converted to the type it names, then checked against the part of
// JSON Schema the product's tools use. The failure's text goes to the model.
validate_tool_arguments :: proc(
	tool_name: string,
	schema: json.Value,
	arguments: json.Value,
) -> (
	json.Value,
	Error,
) {
	coerced := coerce(schema, arguments)
	problems: [dynamic]string
	check(schema, coerced, "", &problems)
	if len(problems) == 0 {
		return coerced, nil
	}
	return nil, Failure {
		fmt.aprintf(
			"Validation failed for tool \"%s\":\n%s\n\nReceived arguments:\n%s",
			tool_name,
			strings.join(problems[:], "\n"),
			json.to_string(arguments, .Pretty),
		),
	}
}

@(private = "file")
types_of :: proc(schema: json.Value) -> []string {
	types: [dynamic]string
	#partial switch type in json.get(schema, "type") {
	case string:
		append(&types, type)
	case json.Array:
		for item in type {
			if name, is_name := item.(string); is_name {
				append(&types, name)
			}
		}
	}
	return types[:]
}

@(private = "file")
coerce :: proc(schema, value: json.Value) -> json.Value {
	for type in types_of(schema) {
		if converted, ok := convert(type, value); ok {
			return coerce_children(schema, converted)
		}
	}
	return coerce_children(schema, value)
}

@(private = "file")
convert :: proc(type: string, value: json.Value) -> (converted: json.Value, ok: bool) {
	#partial switch v in value {
	case string:
		text := strings.trim_space(v)
		switch type {
		case "number":
			return number_of(parse_float(text) or_return), true
		case "integer":
			return parse_integer(text)
		case "boolean":
			switch {
			case strings.equal_fold(text, "true"):
				return true, true
			case strings.equal_fold(text, "false"):
				return false, true
			}
		}
	case bool, i64, u64, f64:
		if type == "string" {
			return json.to_string(value), true
		}
	}
	return nil, false
}

@(private = "file")
is_digits :: proc(text: string) -> bool {
	for c in transmute([]byte)text {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

@(private = "file")
unsigned :: proc(text: string) -> string {
	return len(text) > 0 && (text[0] == '+' || text[0] == '-') ? text[1:] : text
}

@(private = "file")
parse_integer :: proc(text: string) -> (number: i64, ok: bool) {
	digits := unsigned(text)
	if digits == "" || !is_digits(digits) {
		return 0, false
	}
	return strconv.parse_i64_of_base(text, 10)
}

// The floats the Rust release reads: decimal digits with an optional point and
// exponent, or a word for infinity or NaN. No other base and no `_`.
@(private = "file")
parse_float :: proc(text: string) -> (number: f64, ok: bool) {
	body := unsigned(text)
	for word in ([]string{"inf", "infinity", "nan"}) {
		if strings.equal_fold(body, word) {
			return strconv.parse_f64(text)
		}
	}
	exponent_at := strings.index_any(body, "eE")
	mantissa := exponent_at < 0 ? body : body[:exponent_at]
	if exponent_at >= 0 {
		exponent := unsigned(body[exponent_at + 1:])
		if exponent == "" || !is_digits(exponent) {
			return 0, false
		}
	}
	whole, _, fraction := strings.partition(mantissa, ".")
	if whole == "" && fraction == "" || !is_digits(whole) || !is_digits(fraction) {
		return 0, false
	}
	// `strconv` wants a digit on both sides of the point.
	sign := text[:len(text) - len(body)]
	tail := exponent_at < 0 ? "" : body[exponent_at:]
	number, ok = strconv.parse_f64(
		strings.concatenate({sign, "0", whole, ".", fraction, "0", tail}),
	)
	// Out of range reads as infinity, which `number_of` has no document for.
	return number, ok || number - number != 0
}

// A whole number is an integer while every one near it has a float of its own.
@(private = "file")
number_of :: proc(number: f64) -> json.Value {
	MAX_EXACT :: 1 << 53
	if number - number != 0 {
		return nil
	}
	if abs(number) < MAX_EXACT && f64(i64(number)) == number {
		return i64(number)
	}
	return number
}

@(private = "file")
coerce_children :: proc(schema, value: json.Value) -> json.Value {
	// The Rust release looks into an array only when its schema has `properties`
	// too. The model has always been answered that way, so it stays.
	properties, has_properties := json.get(schema, "properties").(json.Object)
	if !has_properties {
		return value
	}
	#partial switch v in value {
	case json.Object:
		additional, has_additional := json.get(schema, "additionalProperties").(json.Object)
		members := make([]json.Member, len(v))
		for member, i in v {
			sub_schema, named := json.get(json.Value(properties), member.key)
			if !named && has_additional {
				sub_schema = json.Value(additional)
			}
			members[i] = {member.key, coerce(sub_schema, member.value)}
		}
		return json.Object(members)
	case json.Array:
		items := make([]json.Value, len(v))
		for item, i in v {
			items[i] = coerce(item_schema(schema, i), item)
		}
		return json.Array(items)
	}
	return value
}

// The schema of an array's `index`th item: `items` gives one for each place, or
// one for all. No schema is null, which asks nothing.
@(private = "file")
item_schema :: proc(schema: json.Value, index: int) -> json.Value {
	items := json.get(schema, "items")
	if places, is_tuple := items.(json.Array); is_tuple {
		return index < len(places) ? places[index] : nil
	}
	return items
}

@(private = "file")
check :: proc(schema, value: json.Value, path: string, problems: ^[dynamic]string) {
	complain :: proc(problems: ^[dynamic]string, path: string, format: string, args: ..any) {
		message := fmt.aprintf(format, ..args)
		append(problems, fmt.aprintf("  - %s: %s", path == "" ? "root" : path, message))
	}
	within :: proc(path: string, step: string) -> string {
		return path == "" ? step : strings.concatenate({path, ".", step})
	}

	types := types_of(schema)
	object_schema := false
	matched := len(types) == 0
	for type in types {
		matched ||= type_matches(type, value)
		object_schema ||= type == "object"
	}
	if !matched {
		complain(
			problems,
			path,
			"Expected %s, received %s",
			strings.join(types, "/"),
			type_name(value),
		)
		return
	}

	if allowed, has_enum := json.get(schema, "enum").(json.Array); has_enum {
		found := false
		for candidate in allowed {
			found ||= json.equal(candidate, value)
		}
		if !found {
			complain(problems, path, "Value did not match any of the expected enum values")
		}
	}
	if constant, has_constant := json.get(schema, "const"); has_constant {
		if !json.equal(constant, value) {
			complain(problems, path, "Value did not match the expected const value")
		}
	}

	switch v in value {
	case nil, bool, string:
	case json.Object:
		properties, has_properties := json.get(schema, "properties")
		if !object_schema && !has_properties {
			return
		}
		named, _ := properties.(json.Object)
		for property in named {
			if item, present := json.get(value, property.key); present {
				check(property.value, item, within(path, property.key), problems)
			}
		}
		required, _ := json.get(schema, "required").(json.Array)
		for item in required {
			name := item.(string) or_continue
			if _, present := json.get(value, name); !present {
				complain(problems, path, "Required property '%s' is missing", name)
			}
		}
		additional, is_bool := json.get(schema, "additionalProperties").(bool)
		if _, is_object := properties.(json.Object); is_object && is_bool && !additional {
			for member in v {
				if _, known := json.get(properties, member.key); !known {
					complain(
						problems,
						within(path, member.key),
						"Property is not allowed by additionalProperties",
					)
				}
			}
		}
	case json.Array:
		for item, i in v {
			check(item_schema(schema, i), item, within(path, fmt.aprint(i)), problems)
		}
	case i64, u64, f64:
		number, _ := json.as_f64(value)
		if minimum, ok := json.as_f64(json.get(schema, "minimum")); ok && number < minimum {
			complain(
				problems,
				path,
				"Expected value to be greater than or equal to %s",
				display(minimum),
			)
		}
		if maximum, ok := json.as_f64(json.get(schema, "maximum")); ok && number > maximum {
			complain(problems, path, "Expected value to be less than or equal to %s", display(maximum))
		}
	}
}

@(private = "file")
display :: proc(number: f64) -> string {
	b := strings.builder_make()
	json.display_float(&b, number)
	return strings.to_string(b)
}

@(private = "file")
type_name :: proc(value: json.Value) -> string {
	switch v in value {
	case nil:
		return "null"
	case bool:
		return "boolean"
	case i64, u64:
		return "integer"
	case f64:
		return "number"
	case string:
		return "string"
	case json.Array:
		return "array"
	case json.Object:
		return "object"
	}
	return "null"
}

// A type JSON Schema does not have asks nothing.
@(private = "file")
type_matches :: proc(type: string, value: json.Value) -> bool {
	switch type {
	case "null", "boolean", "integer", "string", "array", "object":
		return type_name(value) == type
	case "number":
		_, is_number := json.as_f64(value)
		return is_number
	}
	return true
}
