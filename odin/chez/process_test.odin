package chez

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

_ :: posix // which Windows does not use

// What measures or changes the whole process is tested in one of its own: this
// binary, started again with the check's name in CHECK.
CHECK :: "PA_CHEZ_CHECK"

@(private)
Check :: struct {
	name:  string,
	run:   proc(),
	// What it writes to stderr, when the process is to abort.
	abort: string,
}

@(private, rodata)
checks := [?]Check {
	{name = "threads that boot at once share one Chez", run = threads_boot_at_once},
	{name = "a thread's context ends with it", run = contexts_end},
	{name = "boot keeps the signal handlers", run = signal_handlers_stay},
	{name = "what a sandbox held is freed with it", run = sandboxes_are_freed},
	{name = "a large live set moves to the oldest generation", run = live_data_ages},
	{name = "a collection by somebody else is recorded", run = foreign_collections_count},
	{name = "the heap cap ends a runaway cell", run = runaway_cell_ends},
	{name = "the heap cap ends the cells of two threads", run = capped_threads},
	{name = "out of memory calls the hook and aborts", run = run_out_of_memory, abort = "the hook ran on the doomed thread"},
}

@(init, private)
run_the_named_check :: proc "contextless" () {
	context = runtime.default_context()
	buffer: [256]byte
	name, _ := os.lookup_env(buffer[:], CHECK)
	if name == "" {
		return
	}
	for check in checks {
		if check.name == name {
			check.run()
			os.exit(0)
		}
	}
	os.exit(2)
}

@(test)
checks_pass_in_their_own_processes :: proc(t: ^testing.T) {
	Run :: struct {
		check:  Check,
		state:  os.Process_State,
		stderr: string,
	}
	start :: proc(run: ^Run) {
		context.allocator = context.temp_allocator
		inherited, _ := os.environ(context.allocator)
		environment := make([dynamic]string)
		append(&environment, ..inherited)
		append(&environment, fmt.tprintf("%s=%s", CHECK, run.check.name))
		stderr: []byte
		err: os.Error
		program, _ := os.get_executable_path(context.allocator)
		run.state, _, stderr, err = os.process_exec({command = {program}, env = environment[:]}, context.allocator)
		run.stderr = strings.clone(string(stderr) if err == nil else fmt.tprint(err), runtime.default_allocator())
		free_all(context.temp_allocator)
	}

	// Two at a time: one alone may hold 400 MB.
	runs: [len(checks)]Run
	threads: [2]^thread.Thread
	next: int
	Queue :: struct {
		runs: []Run,
		next: ^int,
	}
	for &worker in threads {
		worker = thread.create_and_start_with_poly_data(Queue{runs[:], &next}, proc(queue: Queue) {
				for {
					i := sync.atomic_add(queue.next, 1)
					if i >= len(queue.runs) {
						return
					}
					queue.runs[i].check = checks[i]
					start(&queue.runs[i])
				}
			}, context)
	}
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	for run in runs {
		passed := run.state.success
		if run.check.abort != "" {
			passed = !passed && strings.contains(run.stderr, run.check.abort)
		}
		testing.expectf(t, passed, "%s: %v\n%s", run.check.name, run.state, run.stderr)
		delete(run.stderr, runtime.default_allocator())
	}
}

@(private)
expect :: proc(condition: bool, format: string, args: ..any, loc := #caller_location) {
	if !condition {
		fmt.eprintf("%v: ", loc)
		fmt.eprintfln(format, ..args)
		os.exit(1)
	}
}

@(private)
expect_value :: proc(got, wanted: $T, loc := #caller_location) {
	expect(got == wanted, "got %v, wanted %v", got, wanted, loc = loc)
}

@(private)
threads_boot_at_once :: proc() {
	Racer :: struct {
		start:  ^sync.Barrier,
		number: int,
		report: Report,
	}
	start: sync.Barrier
	racers: [8]Racer
	threads: [8]^thread.Thread
	sync.barrier_init(&start, len(racers))
	for &racer, i in racers {
		racer = {start = &start, number = i}
		threads[i] = thread.create_and_start_with_poly_data(&racer, proc(racer: ^Racer) {
				sync.barrier_wait(racer.start)
				expect_value(boot(), nil)
				sandbox := must_make(allow())
				racer.report = run_cell(&sandbox, fmt.tprintf("(* %d 2)", racer.number))
				destroy_sandbox(&sandbox)
			}, context)
	}
	for racer, i in racers {
		thread.join(threads[i])
		expect_value(racers[i].report, value(fmt.tprint(racer.number * 2)))
	}
}

// The threads Chez keeps a context for. They are asked for in its own
// environment, where no sandbox reaches.
@(private)
context_count :: proc() -> int {
	enter()
	defer leave()
	return integer(evaluate("(length (#%$thread-list))"))
}

@(private)
contexts_end :: proc() {
	expect_value(boot(), nil)
	before := context_count()
	for _ in 0 ..< 5 {
		ran := thread.create_and_start(proc() {
			sandbox := must_make(allow())
			expect_value(run_cell(&sandbox, "(+ 1 2)"), value("3"))
			destroy_sandbox(&sandbox)
		})
		thread.join(ran)
	}
	expect_value(context_count(), before)
}

@(private)
signal_handlers_stay :: proc() {
	when ODIN_OS != .Windows {
		handler :: proc "c" (_: posix.Signal) {}
		signals := [?]posix.Signal{.SIGINT, .SIGQUIT, .SIGILL, .SIGFPE, .SIGBUS, .SIGSEGV, .SIGPIPE}
		for signal in signals[1:] {
			action := posix.sigaction_t{sa_handler = handler, sa_flags = {.ONSTACK}}
			posix.sigaction(signal, &action, nil)
		}
		// The first stays with the system's default.
		expect_value(boot(), nil)
		for signal, i in signals {
			action: posix.sigaction_t
			posix.sigaction(signal, nil, &action)
			expect(
				action.sa_handler == (nil if i == 0 else handler) && (.ONSTACK in action.sa_flags) == (i != 0),
				"%v was changed",
				signal,
			)
		}
	}
}

MEASURING :: "collect collect-maximum-generation bytes-allocated max quotient vector-length"

// What the heap holds once everything was collected, which a cell may do while
// no other thread runs one.
@(private)
live_bytes :: proc(sandbox: ^Sandbox) -> int {
	report := run_cell(sandbox, "(collect (collect-maximum-generation)) (bytes-allocated)")
	bytes, is_count := strconv.parse_int(report.text)
	expect(is_count, "%v", report)
	return bytes
}

@(private)
sandboxes_are_freed :: proc() {
	probe := must_make(allow(MEASURING))
	session := must_make(allow())
	before := live_bytes(&probe)
	// 16 MB, held by a definition and by a procedure that refers to it.
	run_cell(&session, "(define big (make-vector 2000000 0)) (define (get) big)")
	held := live_bytes(&probe)
	destroy_sandbox(&session)
	after := live_bytes(&probe)
	expect(held >= before + 15 * MIB, "%d bytes became %d", before, held)
	expect(after < before + 2 * MIB, "%d bytes became %d", before, after)
}

@(private)
live_data_ages :: proc() {
	sandbox := must_make(allow(MEASURING))
	// 128 MB that stay, then about 200 MB that do not: a few more trips.
	kept := run_cell(
		&sandbox,
		`(define (build n acc) (if (= n 0) acc (build (- n 1) (cons (list n n n) acc))))
		 (define kept (build 2000000 '()))
		 (car (car kept))`,
	)
	expect_value(kept, value("1"))
	churned := run_cell(
		&sandbox,
		`(let loop ([i 0] [last #f])
		   (if (= i 200000) (vector-length last) (loop (+ i 1) (make-vector 120 i))))`,
	)
	expect_value(churned, value("120"))
	oldest := run_cell(&sandbox, "(> (bytes-allocated (collect-maximum-generation)) 120000000)")
	expect_value(oldest, value("#t"))
	expect_value(run_cell(&sandbox, "(collect-maximum-generation)"), value(fmt.tprint(OLDEST)))
}

// A cell that may `collect` empties OLDEST. The policy has to hear of it: by what
// lived there before, OLD would be let grow to 340 MB.
@(private)
foreign_collections_count :: proc() {
	sandbox := must_make(allow(MEASURING))
	expect(policy.oldest_live > 0, "the collection at boot was not recorded")
	kept := run_cell(
		&sandbox,
		`(define (build n acc) (if (= n 0) acc (build (- n 1) (cons (list n n n) acc))))
		 (define kept (build 6000000 '()))
		 (length kept)`,
	)
	expect_value(kept, value("6000000"))
	dropped := run_cell(
		&sandbox,
		`(set! kept #f)
		 (collect (collect-maximum-generation))
		 (< (bytes-allocated (collect-maximum-generation)) 64000000)`,
	)
	expect_value(dropped, value("#t"))
	// Lists of 64 MB, each dead once the next is there: they die in OLD.
	most := run_cell(
		&sandbox,
		`(define recent '())
		 (let loop ([i 0] [most 0])
		   (if (= i 16)
		       (quotient most 1048576)
		       (begin
		         (set! recent (build 1000000 '()))
		         (loop (+ i 1) (max most (bytes-allocated (- (collect-maximum-generation) 1)))))))`,
	)
	megabytes, _ := strconv.parse_int(most.text)
	expect(megabytes > 0 && megabytes < 250, "%v", most)
}

@(private)
runaway_cell_ends :: proc() {
	sandbox := must_make(allow(MEASURING))
	set_heap_cap(uint(live_bytes(&sandbox)) + 128 * MIB)
	// Were there no cap, the budget would end it at about a gigabyte.
	budget := Step_Budget{limit = 50_000_000}
	runaway := run_cell(&sandbox, "(let loop ([l '()]) (loop (cons (make-vector 100 0) l)))", steps = &budget)
	expect_value(runaway.ending, Ending.Heap_Cap_Exceeded)
	expect(strings.has_prefix(runaway.text, "heap cap of "), "%v", runaway)
	expect_value(run_cell(&sandbox, "(length (list 1 2 3))"), value("3"))
}

// Two threads run cells while what lives is over the cap. Each of their cells is
// ended, and asks for the collection that decides anew while the other thread
// may be running: Chez refuses `collect` then, except where the runtime does it,
// and a refusal there would end the process.
@(private)
capped_threads :: proc() {
	// Many slices, and nothing allocated.
	LONG :: "(let loop ([i 0]) (if (= i 100000) i (loop (+ i 1))))"

	sandbox := must_make(allow(MEASURING))
	baseline := live_bytes(&sandbox)
	run_cell(
		&sandbox,
		`(define kept (let loop ([i 0] [l '()])
		   (if (= i 512) l (loop (+ i 1) (cons (make-vector 16384 0) l)))))`,
	)
	set_heap_cap(uint(baseline) + 32 * MIB)
	tripping := run_cell(
		&sandbox,
		"(let loop ([i 0]) (when (< i 1000000) (make-vector 6 i) (loop (+ i 1))))",
	)
	expect_value(tripping.ending, Ending.Heap_Cap_Exceeded)

	Other :: struct {
		ran:              sync.Sema,
		stop:             bool,
		capped, finished: int,
	}
	other: Other
	running := thread.create_and_start_with_poly_data(&other, proc(other: ^Other) {
			sandbox := must_make(allow())
			for !sync.atomic_load(&other.stop) {
				report := run_cell(&sandbox, LONG)
				if report.ending == .Heap_Cap_Exceeded {
					other.capped += 1
				} else {
					expect_value(report, value("100000"))
					other.finished += 1
				}
				sync.sema_post(&other.ran)
			}
		}, context)
	sync.sema_wait(&other.ran)
	for _ in 0 ..< 10 {
		expect_value(run_cell(&sandbox, LONG).ending, Ending.Heap_Cap_Exceeded)
	}
	expect_value(run_cell(&sandbox, "(set! kept #f) (null? kept)"), value("#f"))
	// The verdict may stand for one more; the collection after it lifts it.
	run_cell(&sandbox, LONG)
	expect_value(run_cell(&sandbox, LONG), value("100000"))
	sync.atomic_store(&other.stop, true)
	thread.join(running)
	expect(other.capped > 0, "the other thread's cells all finished: %v", other.finished)
}

@(private, thread_local)
is_doomed: bool

@(private)
run_out_of_memory :: proc() {
	hook :: proc "contextless" () {
		context = runtime.default_context()
		fmt.eprintln("the hook ran on the", "doomed" if is_doomed else "wrong", "thread")
	}
	expect_value(set_fatal_exit(hook), true)
	expect_value(set_fatal_exit(proc "contextless" () {libc.exit(0)}), false)
	doomed := thread.create_and_start(proc() {
		is_doomed = true
		sandbox := must_make({"make-bytevector", "expt"})
		// 64 PiB, more than any address space here. macOS grants 64 TiB.
		run_cell(&sandbox, "(make-bytevector (expt 2 56))")
	})
	thread.join(doomed)
}
