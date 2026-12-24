package telemetry

import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:time"
import "pa:json"

// What a property can hold. Null is `nil`.
Value :: union {
	bool,
	i64,
	f64,
	string,
	Timings,
}

// How long each phase of something took.
Timings :: distinct []Timing

Timing :: struct {
	phase:        string,
	milliseconds: i64,
}

Property :: struct {
	key:   string,
	value: Value,
}

// One event as sinks receive it. `id` is a random UUID that a repeated delivery
// keeps, so the backend counts the event once.
Event :: struct {
	id:         string,
	name:       string,
	at:         time.Time,
	properties: []Property,
}

// The event as the wire and the local mirror write it, allocated in
// `context.allocator`. It shares the event's text.
@(private)
event_document :: proc(event: Event) -> json.Object {
	members := make([]json.Member, 4)
	members[0] = {"id", event.id}
	members[1] = {"name", event.name}
	members[2] = {"timestamp", timestamp(event.at)}
	members[3] = {"properties", properties_document(event.properties)}
	return json.Object(members)
}

@(private)
properties_document :: proc(properties: []Property) -> json.Object {
	members := make([]json.Member, len(properties))
	for property, i in properties {
		members[i].key = property.key
		switch v in property.value {
		case nil:
		case bool:
			members[i].value = v
		case i64:
			members[i].value = v
		case f64:
			members[i].value = v
		case string:
			members[i].value = v
		case Timings:
			timings := make([]json.Member, len(v))
			for timing, j in v {
				timings[j] = {timing.phase, timing.milliseconds}
			}
			members[i].value = json.Object(timings)
		}
	}
	return json.Object(members)
}

// UTC with milliseconds: `2026-09-29T16:51:45.951Z`.
@(private = "file")
timestamp :: proc(at: time.Time) -> string {
	year, month, day := time.date(at)
	hour, minute, second, nanosecond := time.precise_clock_from_time(at)
	return fmt.aprintf(
		"%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
		year,
		int(month),
		day,
		hour,
		minute,
		second,
		nanosecond / int(time.Millisecond),
	)
}

// Sets `key`, in its place when it is there already.
@(private)
set :: proc(properties: ^[dynamic]Property, property: Property) {
	for &existing in properties {
		if existing.key == property.key {
			existing.value = property.value
			return
		}
	}
	append(properties, property)
}

// The properties of a declared event (`lifecycle.odin`): one per field, named
// as the field is, without those that are nil. They share the event's text.
@(private)
fields_of :: proc(
	event: any,
	allocator: mem.Allocator,
) -> (
	name: string,
	properties: [dynamic]Property,
) {
	properties.allocator = allocator
	for field in reflect.struct_fields_zipped(event.id) {
		if field.name == "_" {
			name = reflect.struct_tag_get(field.tag, "event")
			continue
		}
		value: Value
		switch v in (any{rawptr(uintptr(event.data) + field.offset), field.type.id}) {
		case string:
			value = v
		case i64:
			value = v
		case Maybe(string):
			value = v.? or_continue
		case Maybe(i64):
			value = v.? or_continue
		case:
			fmt.panicf("telemetry: a property cannot be %v", field.type.id)
		}
		append(&properties, Property{field.name, value})
	}
	return name, properties
}
