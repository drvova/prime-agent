package main

// Background shell jobs of an eval session (shell access). Each job is a shell in its
// own process group whose output a reader thread collects (the newest MAX_JOB_OUTPUT
// bytes are kept). A job runs until its shell exits (its group is then killed), it is
// cancelled, or its session ends, which kills every job it started.
//   job-start command        -> job id
//   job-status id tail-lines -> "running" | "exited <status>", newline, output
//   job-wait id ms           -> as job-status, once the job ends or the wait passes
//   job-cancel id            -> "true" if it was running
//   job-list                 -> one "<id> <state> <command>" line per job
import "base:runtime"
import c "core:c"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"
import "core:time"

MAX_JOBS :: 32
MAX_JOB_OUTPUT :: 1024 * 1024

Job :: struct {
	id:      int,
	pid:     posix.pid_t,
	command: string,
	output:  posix.FD,
	mutex:   sync.Mutex,
	buffer:  [dynamic]u8,
	dropped: int,
	done:     bool,
	stopping: bool,
	status:  c.int,
	reader:  ^thread.Thread,
}

@(private = "file")
JOB_DRAIN :: time.Second

// The job ends when its shell exits, as a foreground shell does: the group is killed and
// output already written is drained (until quiet, EOF or JOB_DRAIN), so a descendant that
// left the group and keeps the pipe open cannot keep the job, or its session, alive.
@(private = "file")
collect :: proc(job: ^Job) {
	chunk: [16 * 1024]u8
	exited: time.Time
	for !sync.atomic_load(&job.stopping) {
		pfd := posix.pollfd{fd = job.output, events = {.IN}}
		ready := posix.poll(&pfd, 1, 50)
		if ready < 0 && posix.errno() == .EINTR do continue
		if ready > 0 {
			n := posix.read(job.output, &chunk[0], len(chunk))
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 do break
			sync.mutex_lock(&job.mutex)
			append(&job.buffer, ..chunk[:n])
			if over := len(job.buffer) - MAX_JOB_OUTPUT; over > 0 {
				remove_range(&job.buffer, 0, over)
				job.dropped += over
			}
			sync.mutex_unlock(&job.mutex)
			if exited != {} && time.since(exited) > JOB_DRAIN do break
			continue
		}
		if ready < 0 || exited != {} do break
		if leader_exited(job.pid) {
			exited = time.now()
			posix.kill(-job.pid, .SIGKILL) // the leader is a zombie: its group id is still ours
		}
	}
	// Reaped under the lock, so a cancel never signals a group id that may be reused.
	sync.mutex_lock(&job.mutex)
	posix.kill(-job.pid, .SIGKILL)
	status: c.int
	for posix.waitpid(job.pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	job.status = status
	job.done = true
	sync.mutex_unlock(&job.mutex)
}

// Whether the leader has exited, without reaping it.
@(private = "file")
leader_exited :: proc(pid: posix.pid_t) -> bool {
	info: linux.Sig_Info
	err := linux.waitid(.PID, linux.Id(pid), &info, {.WEXITED, .WNOHANG, .WNOWAIT}, nil)
	return err == .NONE && info.pid != 0
}

job_start :: proc(policy: ^Policy, command: string) -> (bool, string) {
	id := job_launch(policy, command)
	if id < 0 do return false, "too many jobs in this session" if id == -2 else "cannot start shell"
	return true, strconv.write_int(make([]u8, 24), i64(id), 10)
}

// Jobs outlive the request, so they live on the heap.
@(private = "file")
job_launch :: proc(policy: ^Policy, command: string) -> int {
	context.allocator = runtime.heap_allocator()
	if len(policy.jobs) >= MAX_JOBS do return -2
	pid, output := spawn_shell(policy^, command)
	if pid < 0 do return -1
	job := new(Job)
	job^ = {id = len(policy.jobs) + 1, pid = pid, command = strings.clone(command), output = output}
	job.buffer = make([dynamic]u8)
	job.reader = thread.create_and_start_with_poly_data(job, collect)
	append(&policy.jobs, job)
	return job.id
}

@(private = "file")
find_job :: proc(policy: ^Policy, id_text: string) -> ^Job {
	id, ok := strconv.parse_int(id_text, 10)
	if !ok || id < 1 || id > len(policy.jobs) do return nil
	return policy.jobs[id - 1]
}

@(private = "file")
describe :: proc(job: ^Job, tail_lines: int) -> string {
	b := strings.builder_make()
	sync.mutex_lock(&job.mutex)
	defer sync.mutex_unlock(&job.mutex)
	if !job.done do strings.write_string(&b, "running")
	else {
		strings.write_string(&b, "exited ")
		code := int(posix.WEXITSTATUS(job.status)) if posix.WIFEXITED(job.status) else -int(posix.WTERMSIG(job.status))
		strings.write_int(&b, code)
	}
	strings.write_byte(&b, '\n')
	text := string(job.buffer[:])
	if tail_lines > 0 {
		// The last tail_lines lines; a final newline ends a line rather than starting one.
		start := len(text) - 1 if strings.has_suffix(text, "\n") else len(text)
		for _ in 0 ..< tail_lines {
			i := strings.last_index_byte(text[:max(start, 0)], '\n')
			start = i
			if i < 0 do break
		}
		text = text[start + 1:]
	}
	text = text[max(len(text) - MAX_CAP_OUTPUT, 0):]
	if job.dropped > 0 && tail_lines == 0 do strings.write_string(&b, "[earlier output dropped]\n")
	strings.write_string(&b, text)
	return strings.to_string(b)
}

job_status :: proc(policy: ^Policy, id_text, tail_text: string) -> (bool, string) {
	job := find_job(policy, id_text)
	if job == nil do return false, "no such job"
	return true, describe(job, strconv.parse_int(tail_text, 10) or_else 0)
}

job_wait :: proc(policy: ^Policy, id_text, ms_text: string, deadline: time.Time) -> (bool, string) {
	job := find_job(policy, id_text)
	if job == nil do return false, "no such job"
	ms := clamp(strconv.parse_int(ms_text, 10) or_else 10_000, 0, 3_600_000)
	stop := time.time_add(time.now(), time.Duration(ms) * time.Millisecond)
	if time.diff(deadline, stop) > 0 do stop = deadline
	for time.diff(time.now(), stop) > 0 && !sync.atomic_load(&cancel_requested) {
		sync.mutex_lock(&job.mutex)
		done := job.done
		sync.mutex_unlock(&job.mutex)
		if done do break
		time.sleep(20 * time.Millisecond)
	}
	return true, describe(job, 0)
}

job_cancel :: proc(policy: ^Policy, id_text: string) -> (bool, string) {
	job := find_job(policy, id_text)
	if job == nil do return false, "no such job"
	sync.mutex_lock(&job.mutex)
	running := !job.done
	if running do posix.kill(-job.pid, .SIGKILL) // under the lock: not yet reaped
	sync.mutex_unlock(&job.mutex)
	return true, "true" if running else "false"
}

job_list :: proc(policy: ^Policy) -> (bool, string) {
	b := strings.builder_make()
	for job in policy.jobs {
		sync.mutex_lock(&job.mutex)
		state := "exited" if job.done else "running"
		sync.mutex_unlock(&job.mutex)
		strings.write_int(&b, job.id)
		strings.write_byte(&b, ' ')
		strings.write_string(&b, state)
		strings.write_byte(&b, ' ')
		strings.write_string(&b, job.command[:min(len(job.command), 200)])
		strings.write_byte(&b, '\n')
	}
	return true, strings.to_string(b)
}

// Kills every job and waits for its reader, which reaps it.
end_jobs :: proc(jobs: [dynamic]^Job) {
	for job in jobs {
		sync.atomic_store(&job.stopping, true)
		sync.mutex_lock(&job.mutex)
		if !job.done do posix.kill(-job.pid, .SIGKILL)
		sync.mutex_unlock(&job.mutex)
	}
	for job in jobs {
		thread.join(job.reader)
		thread.destroy(job.reader)
		posix.close(job.output)
		delete(job.buffer)
		delete(job.command)
		free(job)
	}
	delete(jobs)
}
