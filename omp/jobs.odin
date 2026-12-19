package main

// Background shell jobs of an eval session: the process lifecycle under host Janet's job
// registry (agent/jobs.janet), which reaches it through native/session-job (session.odin)
// and lets cells reach it through hosted requests. Each job is a shell in its own process
// group whose output a reader thread collects (the newest MAX_JOB_OUTPUT bytes are kept).
// A job runs until its shell exits (its group is then killed), it is cancelled, or its
// session ends, which kills every job it started. Only the main thread touches a
// session's job list; a job's state is under its mutex.
import "base:runtime"
import c "core:c"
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

// Starts command as the session's next job: its number, or why not. Refused as a cell's
// own command is: without :shell access, or for an untrusted turn (the running cell's).
// Jobs outlive the request, so they live on the heap.
job_start :: proc(policy: ^Policy, command: string) -> (int, string) {
	if refusal := untrusted_refusal(policy^, "job-start"); refusal != "" do return 0, refusal
	if refusal := needs(policy^, .Shell); refusal != "" do return 0, refusal
	context.allocator = runtime.heap_allocator()
	if len(policy.jobs) >= MAX_JOBS do return 0, "too many jobs in this session"
	pid, output := spawn_shell(policy^, command)
	if pid < 0 do return 0, "cannot start shell"
	job := new(Job)
	job^ = {id = len(policy.jobs) + 1, pid = pid, output = output}
	job.buffer = make([dynamic]u8)
	job.reader = thread.create_and_start_with_poly_data(job, collect)
	append(&policy.jobs, job)
	return job.id, ""
}

find_job :: proc(policy: ^Policy, id: int) -> ^Job {
	return policy.jobs[id - 1] if id >= 1 && id <= len(policy.jobs) else nil
}

// Whether it runs; once it has ended, its exit status (or -signal). dropped: output was
// dropped from its start.
job_state :: proc(job: ^Job) -> (running: bool, code: int, dropped: bool) {
	sync.mutex_lock(&job.mutex)
	defer sync.mutex_unlock(&job.mutex)
	if job.done do code = int(posix.WEXITSTATUS(job.status)) if posix.WIFEXITED(job.status) else -int(posix.WTERMSIG(job.status))
	return !job.done, code, job.dropped > 0
}

// The newest MAX_CAP_OUTPUT bytes of its output (temporary memory).
job_output :: proc(job: ^Job) -> string {
	sync.mutex_lock(&job.mutex)
	defer sync.mutex_unlock(&job.mutex)
	return strings.clone(string(job.buffer[max(len(job.buffer) - MAX_CAP_OUTPUT, 0):]), context.temp_allocator)
}

// Kills its group; whether it was still running.
job_cancel :: proc(job: ^Job) -> bool {
	sync.mutex_lock(&job.mutex)
	defer sync.mutex_unlock(&job.mutex)
	if !job.done do posix.kill(-job.pid, .SIGKILL) // under the lock: not yet reaped
	return !job.done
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
		free(job)
	}
	delete(jobs)
}
