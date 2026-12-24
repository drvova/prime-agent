package telemetry

import "core:fmt"
import "core:strings"
import "core:testing"
import "pa:json"
import "pa:wire"

// What the Rust crate answered (`crates/pa-telemetry/examples/record_golden.rs`).
@(private = "file")
recorded :: proc(section: string) -> json.Array {
	golden, err := json.parse(#load("testdata/golden.json", string))
	assert(err == nil)
	return json.get(golden, section).(json.Array)
}

@(private = "file")
expect_same :: proc(t: ^testing.T, got, want: json.Value, about: any, loc := #caller_location) {
	testing.expectf(
		t,
		json.equal(got, want),
		"%v: %s, not %s",
		about,
		json.to_string(got),
		json.to_string(want),
		loc = loc,
	)
}

@(private = "file")
kind_document :: proc(kind: Kind) -> json.Value {
	Document :: struct {
		is:       string,
		values:   []string `wire:",omit"`,
		fallback: string `wire:",omit"`,
		max:      json.Value `wire:",omit"`,
		integer:  Maybe(bool),
		nullable: Maybe(bool),
	}
	d: Document
	switch k in kind {
	case nil:
	case Choice:
		d = {is = "choice", values = strings.fields(k.words), fallback = k.fallback, nullable = false}
	case Nullable_Choice:
		d = {is = "choice", values = strings.fields(k.words), fallback = k.fallback, nullable = true}
	case Whole:
		d = {is = "number", max = k.max, integer = true, nullable = k.null == .Kept}
	case Percent:
		d = {is = "number", max = k.max, integer = false, nullable = false}
	case Cost:
		d = {is = "cost", max = 1_000_000.0, nullable = true}
	case Boolean:
		d = {is = "boolean", nullable = false}
	case Uuid:
		d.is = "uuid"
	case Version:
		d.is = "version"
	case Text:
		d = {is = "text", max = i64(k.max)}
	case Timings_Map:
		d.is = "map"
	}
	return wire.encode(d)
}

// The keys a family spells, one by one.
@(private = "file")
keys_of :: proc(pattern: string, words: []string, keys: ^[dynamic]string) {
	if len(words) == 0 {
		append(keys, pattern)
		return
	}
	head, _, tail := strings.partition(pattern, "*")
	rest: [dynamic]string
	keys_of(tail, words[1:], &rest)
	for word in strings.fields(words[0]) {
		for end in rest {
			append(keys, strings.concatenate({head, word, end}))
		}
	}
}

@(private = "file")
expect_rules :: proc(t: ^testing.T, rules: []Property_Rule, want: json.Value, about: string) {
	want := want.(json.Array)
	testing.expectf(t, len(rules) == len(want), "%s: %d rules", about, len(rules))
	for rule, i in rules {
		if i < len(want) {
			testing.expect_value(t, rule.key, json.get(want[i], "key").(string))
			expect_same(t, rule.presence == .Required, json.get(want[i], "required"), rule.key)
			expect_same(t, kind_document(rule.kind), json.get(want[i], "kind"), rule.key)
		}
	}
}

// Every event and property the Rust release could send, and no other, under
// the same rule.
@(test)
the_catalog_is_the_rust_releases :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	expect_rules(t, base_rules, recorded("base"), "base")
	events := recorded("events")
	count := 0
	for group in ([?][]Event_Rule{session_events, lifecycle_events, client_events}) {
		count += len(group)
	}
	count += len(capability_events_before_session_end) + len(capability_events_after_session_end)
	testing.expect_value(t, count, len(events))
	for event in events {
		name := json.get(event, "name").(string)
		rule, known := lookup(name)
		if !testing.expectf(t, known, "%q is missing", name) {
			continue
		}
		want := json.get(event, "properties").(json.Array)
		keys: [dynamic]string
		for property in rule.properties {
			append(&keys, property.key)
		}
		for family in rule.families {
			keys_of(family.pattern, family.words, &keys)
		}
		testing.expectf(t, len(keys) == len(want), "%q: %d keys", name, len(keys))
		// The backend drops an event with more keys than this.
		testing.expectf(t, len(keys) + len(base_rules) <= 128, "%q: %d keys", name, len(keys))
		for property in want {
			key := json.get(property, "key").(string)
			at := -1
			for candidate, i in keys {
				if candidate == key {
					at = i
				}
			}
			if !testing.expectf(t, at >= 0, "%q lacks %q", name, key) {
				continue
			}
			required := at < len(rule.properties) && rule.properties[at].presence == .Required
			expect_same(t, required, json.get(property, "required"), key)
			kind, _ := kind_of(rule, key)
			expect_same(t, kind_document(kind), json.get(property, "kind"), key)
		}
	}
}

// A session's capability counter emits these lists as they stand.
@(test)
capability_events_keep_their_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for list in ([?]struct {
			section: string,
			events:  []Event_Rule,
		} {
			{"before_session_end", capability_events_before_session_end},
			{"after_session_end", capability_events_after_session_end},
		}) {
		names := make([]json.Value, len(list.events))
		for event, i in list.events {
			names[i] = event.name
			recorded_rules: json.Value
			for recorded_event in recorded("events") {
				if json.get(recorded_event, "name").(string) == event.name {
					recorded_rules = json.get(recorded_event, "properties")
				}
			}
			expect_rules(t, event.properties, recorded_rules, event.name)
		}
		expect_same(t, json.Array(names), recorded(list.section), list.section)
	}
}

@(private = "file")
value_of :: proc(document: json.Value) -> Value {
	#partial switch v in document {
	case bool:
		return v
	case i64:
		return v
	case f64:
		return v
	case string:
		return v
	}
	return nil
}

@(test)
sanitize_answers_as_the_rust_release_does :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for item in recorded("kind_cases") {
		event := json.get(item, "event").(string)
		key := json.get(item, "key").(string)
		for answer in json.get(item, "answers").(json.Array) {
			pair := answer.(json.Array)
			got := sanitize(event, {{key, value_of(pair[0])}})
			about := fmt.tprintf("%s %s of %s", event, key, json.to_string(pair[0]))
			expect_same(t, properties_document(got), pair[1], about)
		}
	}
	for item in recorded("event_cases") {
		event := json.get(item, "event").(string)
		given: [dynamic]Property
		for property in json.get(item, "given").(json.Array) {
			pair := property.(json.Array)
			append(&given, Property{pair[0].(string), value_of(pair[1])})
		}
		got := sanitize(event, given[:])
		expect_same(t, properties_document(got), json.get(item, "answer"), event)
	}
	timings := Timings{{"daemon_ready", 120}}
	got := sanitize("startup", {{"phase_timings", timings}, {"duration_ms", timings}})
	testing.expect_value(t, len(got), 1)
	testing.expect_value(t, got[0].key, "phase_timings")
}

@(test)
names_and_switches_read_as_the_rust_release_reads_them :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for item in recorded("tools") {
		pair := item.(json.Array)
		got := tool_category_names[tool_category(pair[0].(string))]
		expect_same(t, got, pair[1], pair[0])
	}
	for item in recorded("switches") {
		pair := item.(json.Array)
		on, set := parse_switch(pair[0].(string))
		expect_same(t, set ? json.Value(on) : nil, pair[1], pair[0])
	}
	keys: [dynamic]json.Value
	for feature in strings.fields(FEATURE_NAMES) {
		for outcome in strings.fields(FEATURE_OUTCOMES) {
			key, _ := feature_outcome_key(feature, outcome)
			append(&keys, key)
			for name in ([?]string{"agent session ended", "tui exit"}) {
				rule, _ := lookup(name)
				_, declared := kind_of(rule, key)
				testing.expectf(t, declared, "%q may not carry %q", name, key)
			}
		}
	}
	for unknown in ([?][2]string{{"goal", "exploded"}, {"nope", "completed"}}) {
		_, ok := feature_outcome_key(unknown[0], unknown[1])
		testing.expect(t, !ok)
		append(&keys, nil)
	}
	expect_same(t, json.Array(keys[:]), recorded("feature_keys"), "feature keys")
	clear(&keys)
	for stage in strings.fields(INPUT_STAGES + " nope") {
		key, ok := input_stage_key(stage)
		append(&keys, ok ? json.Value(key) : nil)
	}
	expect_same(t, json.Array(keys[:]), recorded("input_keys"), "input keys")
}

@(test)
lifecycle_events_carry_what_the_rust_ones_did :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	attempt := "550e8400-e29b-41d4-a716-446655440000"
	full, least: [4]json.Value
	document :: proc(event: any) -> json.Value {
		name, properties := fields_of(event, context.allocator)
		members := make([]json.Member, 2)
		members[0] = {"name", name}
		members[1] = {"properties", properties_document(properties[:])}
		return json.Object(members)
	}
	onboarding := Onboarding_Stage {
		onboarding_id = attempt,
		stage         = "ready",
		outcome       = "completed",
	}
	startup := Startup_Stage {
		stage       = "ui_ready",
		outcome     = "completed",
		duration_ms = 34,
	}
	installation := Installation_Stage {
		installation_attempt_id = attempt,
		installation_action     = "update",
		installation_source     = "cli",
		stage                   = "download",
		outcome                 = "failed",
	}
	refusal := Homebrew_Refusal {
		kind = "cask",
	}
	least = {document(onboarding), document(startup), document(installation), document(refusal)}
	onboarding.duration_ms = 12
	onboarding.auth_category = "oauth"
	onboarding.entry_reason = "first_setup"
	onboarding.timing_scope = "system_work"
	startup.startup_kind = "cold"
	startup.timing_scope = "system_work"
	installation.reason = "download_failed"
	installation.from_version = "1.0.0"
	installation.target_version = "1.1.0"
	installation.observed_version = "1.0.1"
	installation.duration_ms = 56
	installation.exit_code = 7
	installation.session_restore_total = 3
	installation.session_restore_failed = 1
	full = {document(onboarding), document(startup), document(installation), document(refusal)}
	got := [2][4]json.Value{full, least}
	for want, i in recorded("lifecycle") {
		expect_same(t, got[i / 4][i % 4], want, i)
	}
}

@(test)
base_properties_are_the_rust_releases :: proc(t: ^testing.T) {
	properties := base_properties("0.9.9-beta.3", "interactive")
	defer wire.destroy(&properties)
	context.allocator = context.temp_allocator
	keys := make([]json.Value, len(properties))
	for property, i in properties {
		keys[i] = property.key
	}
	expect_same(t, json.Array(keys), recorded("base_property_keys"), "base properties")
	// The catalog lets every one through as it is.
	kept := sanitize("agent started", properties)
	expect_same(t, properties_document(kept), properties_document(properties), "sanitized")
	document := properties_document(properties)
	testing.expect_value(t, json.get(document, "version").(string), "0.9.9-beta.3")
	when ODIN_OS == .Linux {
		testing.expect_value(t, json.get(document, "os_family").(string), "linux")
		if json.get(document, "libc").(string) == "glibc" {
			version := json.get(document, "libc_version").(string)
			testing.expectf(t, strings.has_prefix(version, "2."), "glibc %q", version)
		}
	}
	testing.expect_value(t, workload_origin("interactive", ""), "interactive")
	testing.expect_value(t, workload_origin("print", "other"), "automated")
	testing.expect_value(t, workload_origin("interactive", " internal "), "internal")
	testing.expect_value(t, workload_origin("print", "test"), "test")
}
