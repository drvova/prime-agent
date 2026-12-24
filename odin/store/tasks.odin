package store

import "core:fmt"

import "pa:events"
import "pa:sqlite"

// Stores a task in place of the one with its id. An id's first save fixes its
// place in `unfinished_tasks`.
save_task :: proc(store: ^Store, task: events.Task) -> (problem: Problem) {
	Save :: struct {
		using task: events.Task,
		now:        u64,
	}
	save := Save {
		task = task,
	}
	problem = write(store, &save, proc(db: ^sqlite.Db, save: ^Save) -> (problem: Problem) {
			save.now = now_ms()
			_, problem = sqlite.run(
				db,
				`INSERT INTO tasks (id, session, priority, state, trigger, prompt, trust, attempts, error, created, updated)
				VALUES (:id, :session, :priority, :state, :trigger, :prompt, :trust, :attempts, :error, :now, :now)
				ON CONFLICT (id) DO UPDATE SET session = excluded.session, priority = excluded.priority,
					state = excluded.state, trigger = excluded.trigger, prompt = excluded.prompt,
					trust = excluded.trust, attempts = excluded.attempts, error = excluded.error,
					updated = excluded.updated`,
				save^,
			)
			return problem
		})
	return problem == nil ? nil : fmt.tprintf("store the task: %s", problem)
}

// The queued and running tasks of a session, in the order their ids were first
// saved. Another session's may be another process's to run.
unfinished_tasks :: proc(
	store: ^Store,
	session: string,
) -> (
	tasks: []events.Task,
	problem: Problem,
) {
	return read_all(
		store,
		events.Task,
		`SELECT id, session, priority, state, trigger, prompt, trust, attempts, error FROM tasks
		WHERE state IN ('queued', 'running') AND session = :session ORDER BY seq`,
		struct {
			session: string,
		}{session},
	)
}

// When a task was last saved, in Unix milliseconds: for one still running after its
// process died, when its run started.
task_saved_at :: proc(store: ^Store, id: string) -> (ms: u64, found: bool, problem: Problem) {
	return read_first(store, u64, "SELECT updated FROM tasks WHERE id = :id", struct {
			id: string,
		}{id})
}
