package chez

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "pa:json"
import "pa:wire"

// The names of the ordinary language, which most cells here use.
@(private)
LANGUAGE :: "define lambda let let* letrec letrec* begin if cond else => when unless case and or not do quote quasiquote unquote unquote-splicing set! + - * < > <= >= = zero? cons car cdr list length null? pair? append vector make-vector vector-ref string-append display newline guard define-syntax syntax-rules ... _ error raise"

@(private)
allow :: proc(more := "") -> []string {
	return strings.fields(fmt.tprint(LANGUAGE, more), context.temp_allocator)
}

@(private)
value :: proc(text: string, output := "") -> Report {
	return {ending = .Value, text = text, output = output}
}

@(private)
must_make :: proc(names: []string, hosts: []Host_Function = nil, loc := #caller_location) -> Sandbox {
	sandbox, problem := make_sandbox(names, hosts)
	fmt.assertf(problem == nil, "%v", problem, loc = loc)
	return sandbox
}

@(private)
Recording :: struct {
	sandboxes:   json.Value,
	collections: [][]i64,
	counts:      []u64,
}

@(private)
Declared :: struct {
	sandboxes:   json.Value,
	// The bytes the generations hold at a trip: the young ones, OLD, OLDEST; and
	// what a collection of everything then leaves, if there is one.
	collections: [][]Maybe(u64),
	counts:      []u64,
}

@(private)
Declared_Sandbox :: struct {
	allow: []string,
	hosts: []string `wire:",optional"`,
	cells: []struct {
		source:  string,
		steps:   Maybe(u64),
		stopped: bool `wire:",optional"`,
	},
}

@(private)
Recorded_Sandbox :: struct {
	problem: Problem,
	reports: []Report `wire:",optional"`,
}

@(private)
recorded_host :: proc(name: string) -> Host_Function {
	switch name {
	case "fail":
		return {name, proc(_: rawptr, input: string) -> (string, Problem) {
				return "", input
			}, nil}
	case "%length":
		return {name, proc(_: rawptr, input: string) -> (string, Problem) {
				return fmt.tprint(len(input)), nil
			}, nil}
	}
	return {name, proc(_: rawptr, input: string) -> (string, Problem) {
			return input, nil
		}, nil}
}

@(private)
read_recording :: proc(t: ^testing.T) -> (declared: Declared, recorded: Recording, ok: bool) {
	scenarios, _ := json.parse(#load("testdata/scenarios.json", string))
	golden, _ := json.parse(#load("testdata/golden.json", string))
	ok = wire.decode(scenarios, &declared) && wire.decode(golden, &recorded)
	testing.expect(t, ok, "the recording is not as declared")
	return
}

// Every cell of `testdata/scenarios.json` ends as it did in the Rust crate, and every
// sandbox that crate refused is refused.
@(test)
cells_end_as_recorded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	declared, recorded, ok := read_recording(t)
	if !ok {
		return
	}

	for member in declared.sandboxes.(json.Object) {
		wanted: Recorded_Sandbox
		scenario: Declared_Sandbox
		testing.expect(t, wire.decode(member.value, &scenario), member.key)
		document, _ := json.get(recorded.sandboxes, member.key)
		testing.expect(t, wire.decode(document, &wanted), member.key)

		hosts := make([]Host_Function, len(scenario.hosts))
		for name, i in scenario.hosts {
			hosts[i] = recorded_host(name)
		}
		sandbox, problem := make_sandbox(scenario.allow, hosts)
		defer destroy_sandbox(&sandbox)
		if refusal, is_refused := wanted.problem.?; is_refused {
			// Rust quoted a name in its own way.
			INVALID :: "invalid Scheme name "
			if strings.has_prefix(refusal, INVALID) {
				testing.expectf(t, strings.has_prefix(problem.? or_else "", INVALID), "%s: %v", member.key, problem)
			} else {
				testing.expect_value(t, problem, wanted.problem)
			}
			continue
		}
		if !testing.expect_value(t, problem, nil) ||
		   !testing.expect_value(t, len(wanted.reports), len(scenario.cells)) {
			continue
		}
		for cell, i in scenario.cells {
			stopped := cell.stopped
			limit, is_limited := cell.steps.?
			budget := Step_Budget{limit = limit}
			report := run_cell(&sandbox, cell.source, &stopped, &budget if is_limited else nil)
			testing.expectf(
				t,
				report == wanted.reports[i],
				"%s: %s\n     got %v\n  wanted %v",
				member.key,
				cell.source,
				report,
				wanted.reports[i],
			)
		}
	}
}

// The policy decides at every trip of the recording as the Rust crate's did.
@(test)
collections_are_due_as_recorded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	declared, recorded, ok := read_recording(t)
	if !ok {
		return
	}

	policy: Collection_Policy
	for trip, i in declared.collections {
		young := young_due(&policy, uint(trip[0].?))
		old := old_due(policy, uint(trip[1].?), uint(trip[2].?))
		if left, is_full := trip[3].?; is_full {
			policy.oldest_live = uint(left)
		}
		testing.expect(t, slice.equal(recorded.collections[i], []i64{i64(young), i64(old)}))
	}
	for count, i in declared.counts {
		testing.expect_value(t, u64(generation_bytes(uint(count))), recorded.counts[i])
	}
}

// A cell on a thread of its own, which says when it runs.
@(private)
Stopped_Cell :: struct {
	source:  string,
	started: sync.Sema,
	stop:    bool,
	ended:   time.Tick,
	report:  Report,
	next:    Report,
}

@(private)
run_until_stopped :: proc(data: rawptr) {
	cell := (^Stopped_Cell)(data)
	started := Host_Function{"started", proc(data: rawptr, _: string) -> (string, Problem) {
			sync.sema_post((^sync.Sema)(data))
			return "", nil
		}, &cell.started}
	sandbox := must_make(allow("dynamic-wind"), {started})
	defer destroy_sandbox(&sandbox)
	cell.report = run_cell(&sandbox, cell.source, &cell.stop)
	cell.ended = time.tick_now()
	cell.next = run_cell(&sandbox, "(+ 1 2)")
	free_all(context.temp_allocator)
}

// Whatever a cell does then, a stop ends it, with what it printed; its sandbox
// goes on.
@(test)
a_running_cell_stops :: proc(t: ^testing.T) {
	// It takes about 0.1 ms; a busy machine may take longer.
	SOON :: 500 * time.Millisecond

	for scenario in ([?][2]string {
			{`(display "before") (started "") (let loop () (loop))`, "before"},
			{`(dynamic-wind (lambda () (display "in"))
			                (lambda () (started "") (let loop () (loop)))
			                (lambda () (let loop () (loop))))`, "in"},
			{`(display "x") (started "") (let f () (guard (c [#t (f)]) (car 1)))`, "x"},
		}) {
		cell := Stopped_Cell{source = scenario[0]}
		running := thread.create_and_start_with_data(&cell, run_until_stopped, context)
		sync.sema_wait(&cell.started)
		stopped := time.tick_now()
		sync.atomic_store(&cell.stop, true)
		thread.join(running)
		thread.destroy(running)
		defer destroy_report(cell.report)
		defer destroy_report(cell.next)

		testing.expect_value(t, cell.report, Report{ending = .Stopped, output = scenario[1]})
		testing.expect_value(t, cell.next, value("3"))
		took := time.tick_diff(stopped, cell.ended)
		testing.expectf(t, took < SOON, "stopped after %v", took)
	}
}

@(test)
a_cell_stops_within_a_slice_of_its_budget :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	sandbox := must_make(allow())
	defer destroy_sandbox(&sandbox)
	budget := Step_Budget{limit = 1_000_000}

	report := run_cell(&sandbox, `(display "before") (let loop () (loop))`, steps = &budget)
	testing.expect_value(t, report, Report{ending = .Steps_Spent, output = "before"})
	used := steps_used(&budget)
	testing.expectf(t, used > 1_000_000 && used <= 1_000_000 + SLICE_STEPS, "stopped after %v steps", used)

	// Each cell counts from zero.
	testing.expect_value(t, run_cell(&sandbox, "(+ 1 2)", steps = &budget), value("3"))
	testing.expect_value(t, steps_used(&budget), 0)
}

@(test)
a_cell_can_raise_its_own_budget :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	COUNT :: "(let loop ([i 0]) (if (= i 1000000) i (loop (+ i 1))))"
	budget := Step_Budget{limit = 100_000}
	raise := Host_Function{"raise-budget", proc(data: rawptr, _: string) -> (string, Problem) {
			set_step_limit((^Step_Budget)(data), 1_000_000_000)
			return "", nil
		}, &budget}
	sandbox := must_make(allow(), {raise})
	defer destroy_sandbox(&sandbox)

	testing.expect_value(t, run_cell(&sandbox, COUNT, steps = &budget).ending, Ending.Steps_Spent)
	testing.expect_value(t, run_cell(&sandbox, `(raise-budget "") ` + COUNT, steps = &budget), value("1000000"))
	testing.expect_value(t, step_limit(&budget), 1_000_000_000)
}

// `number->string` sets the printer's radix while it runs. Where a slice ends
// varies, so a few of these stops are inside it.
@(test)
a_stop_leaves_the_printer_as_it_was :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	sandbox := must_make(allow("number->string"))
	defer destroy_sandbox(&sandbox)
	budget := Step_Budget{limit = 1_000_000}
	for _ in 0 ..< 20 {
		stopped := run_cell(&sandbox, "(let loop () (number->string 255 16) (loop))", steps = &budget)
		testing.expect_value(t, stopped.ending, Ending.Steps_Spent)
		testing.expect_value(t, run_cell(&sandbox, "(list 30 1.5)", steps = &budget), value("(30 1.5)"))
	}
}

// What two threads' cells share here: a place to wait for each other.
@(private)
Meeting :: struct {
	barrier: sync.Barrier,
	reports: [2][2]Report,
}

@(private)
meet :: proc(data: rawptr, _: string) -> (string, Problem) {
	sync.barrier_wait(&(^Meeting)(data).barrier)
	return "met", nil
}

// Two cells that run at the same time, each allocating enough for collections
// that need both threads, see their own definitions only.
@(test)
sandboxes_run_side_by_side_and_apart :: proc(t: ^testing.T) {
	meeting: Meeting
	sync.barrier_init(&meeting.barrier, 2)
	run :: proc(meeting: ^Meeting, i: int) {
		name, other := "a", "b"
		if i == 1 {
			name, other = other, name
		}
		sandbox := must_make(allow(), {{"meet", meet, meeting}})
		defer destroy_sandbox(&sandbox)
		destroy_report(run_cell(&sandbox, fmt.tprintf(`(define who "%s") (define only-%s #t)`, name, name)))
		meeting.reports[i][0] = run_cell(
			&sandbox,
			`(meet "")
			 (let loop ([i 0] [j 0] [keep '()])
			   (cond
			     [(= i 300000) who]
			     [(= j 1000) (loop (+ i 1) 0 '())]
			     [else (loop (+ i 1) (+ j 1) (cons (make-vector 10 i) keep))]))`,
		)
		meeting.reports[i][1] = run_cell(&sandbox, fmt.tprintf("(guard (c [#t 'unbound]) only-%s)", other))
		free_all(context.temp_allocator)
	}
	threads := [?]^thread.Thread {
		thread.create_and_start_with_poly_data2(&meeting, 0, run, context),
		thread.create_and_start_with_poly_data2(&meeting, 1, run, context),
	}
	for running in threads {
		thread.join(running)
		thread.destroy(running)
	}
	testing.expect_value(t, meeting.reports[0], [2]Report{value(`"a"`), value("unbound")})
	testing.expect_value(t, meeting.reports[1], [2]Report{value(`"b"`), value("unbound")})
	for reports in meeting.reports {
		destroy_report(reports[0])
		destroy_report(reports[1])
	}
}

// A thread that waits in a host function keeps no other from collecting.
@(test)
a_blocked_host_function_holds_up_nobody :: proc(t: ^testing.T) {
	meeting: Meeting
	sync.barrier_init(&meeting.barrier, 2)
	blocked := thread.create_and_start_with_poly_data(&meeting, proc(meeting: ^Meeting) {
			sandbox := must_make(allow(), {{"meet", meet, meeting}})
			defer destroy_sandbox(&sandbox)
			// It comes in, and waits there until the other cell is done.
			meeting.reports[0][0] = run_cell(&sandbox, `(meet "") (meet "")`)
			free_all(context.temp_allocator)
		}, context)
	sync.barrier_wait(&meeting.barrier)

	sandbox := must_make(allow("collections"))
	defer destroy_sandbox(&sandbox)
	// About 800 MB of vectors that die young. The test's time limit ends a stall.
	report := run_cell(
		&sandbox,
		`(let ([before (collections)] [last #f])
		   (let loop ([i 0])
		     (when (< i 800000) (set! last (make-vector 120 i)) (loop (+ i 1))))
		   (> (collections) (+ before 10)))`,
	)
	defer destroy_report(report)
	sync.barrier_wait(&meeting.barrier)
	thread.join(blocked)
	thread.destroy(blocked)
	defer destroy_report(meeting.reports[0][0])
	testing.expect_value(t, report, value("#t"))
	testing.expect_value(t, meeting.reports[0][0], value(`"met"`))
}

// A host function runs in the cell's caller's context, and what it allocates to
// answer is gone after each call.
@(test)
answers_are_freed_call_by_call :: proc(t: ^testing.T) {
	most: uint
	context.user_ptr = &most
	host := Host_Function{"answer", proc(_: rawptr, input: string) -> (string, Problem) {
			arena := (^runtime.Arena)(context.temp_allocator.data)
			most := (^uint)(context.user_ptr)
			output := strings.repeat(input, 1000, context.temp_allocator)
			most^ = max(most^, arena.total_capacity)
			return output, nil
		}, nil}
	sandbox := must_make(allow("string-length"), {host})
	defer destroy_sandbox(&sandbox)
	report := run_cell(
		&sandbox,
		`(let loop ([i 0] [n 0]) (if (= i 1000) n (loop (+ i 1) (+ n (string-length (answer "0123456789"))))))`,
	)
	defer destroy_report(report)
	testing.expect_value(t, report, value("10000000"))
	testing.expectf(t, most > 0 && most < 10 * MIB, "%d bytes were kept", most)
}

// A host function's number answers for its own sandbox, and no other.
@(test)
a_host_function_serves_its_own_sandbox :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	echo := recorded_host("echo")
	first := must_make(allow(), {echo})
	defer destroy_sandbox(&first)
	second := must_make(allow(), {echo})
	defer destroy_sandbox(&second)
	testing.expect(t, first.first_host != second.first_host)

	cell := Running_Cell{sandbox = &second, context_ = context}
	cell.context_.temp_allocator = runtime.arena_allocator(&cell.answers)
	defer runtime.arena_destroy(&cell.answers)
	running = &cell
	defer running = nil
	text := "text"
	for number, i in ([?]uint{second.first_host, first.first_host, second.first_host + 1, max(uint)}) {
		length := call_host(number, raw_data(text), len(text))
		testing.expect_value(t, length >= 0, i == 0)
		answer := make([]byte, length if length >= 0 else -1 - length)
		take_reply(raw_data(answer))
		testing.expect_value(t, string(answer), "text" if i == 0 else "this host function is of another sandbox")
	}
}
