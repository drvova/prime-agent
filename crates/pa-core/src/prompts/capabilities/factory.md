# factory: state-machine workflows of child agents

A machine declares states, each backed by a subagent spec, plus guarded transitions. Use it when a workflow needs shape: fan-out, bounded review/fix loops, joins, or one child per list item. A spec is plain data (hashes with symbol keys, lists, strings, numbers), stored as a harness entry of kind `factory` (`(harness-put "factory" name content #:machine spec)`) or as a `MACHINE.md` in the machine library (seeds: `builder`, `pr-manager`, `review-sweep`). The factory ships disabled: until the user runs `/factory on`, the run functions and factory harness writes refuse with `the factory is disabled; run /factory on to enable it`, while `factory-help`, the validation functions, and the machine library still answer. Read `(displayln (factory-help))` before authoring a machine.

- `(factory-help)`: the full guide as a string: authoring rules, guards, joins, cycles, foreach, budgets, and this API with worked examples
- `(factory-run spec-id #:name)`: start a run of the stored factory entry `spec-id`, or of the library machine of that name. Returns at once, and the run continues after the cell and the turn end: `{run_id, spec_id, name, nodes, max_parallel, started, pending}`, plus `{machine, machine_path}` for a library machine. `#:name` labels the run. A run is a job: read its status or live graph, wait for a change, stop or resume it, and list the runs with `job-status`, `job-wait`, `job-cancel` and `job-list` (`(api-help "jobs")`)
- `(factory-validate spec)`: the validation sentences of a spec in machine or dag form; an empty list means it is valid
- `(factory-canonicalize spec)`: the machine form the executor runs, every default applied: `{run, states, transitions}`. Raises the validation sentences
- `(factory-compile-dag dag)`: a dag-form spec compiled to machine form: `{machine, errors}`
- `(factory-topological-order nodes)`: node ids of a dag-form node list in dependency order. Raises on a duplicate id, an unknown dependency, or a cycle
- `(factory-list-machines)`: the machine library's usable machines, sorted by name: a list of `{name, description, version, author, source, path}`
- `(factory-import-machine path)`: validate a `MACHINE.md` file and store it in the personal machine library: `{name, path, created}`
- `(factory-export-machine target out #:overwrite)`: write a stored factory entry's spec, a run's machine, or a library machine as `MACHINE.md` at `out`: `{name, path, source}`. An existing file is refused unless `#:overwrite #t`
