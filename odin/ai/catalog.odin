package ai

import "base:runtime"
import "core:mem/virtual"
import "core:sync"

import "pa:json"
import "pa:wire"

@(private = "file")
Catalog :: struct {
	once:   sync.Once,
	arena:  virtual.Arena,
	models: []Model,
}

@(private = "file")
catalog: Catalog

/*
The models the release was built with, for as long as no newer catalog was fetched:
`catalog.json`, which is edited by hand, sorted by provider. They are read on first
use, stay for the life of the process, and are nobody's to change.
*/
built_in_models :: proc() -> []Model {
	sync.once_do(&catalog.once, proc() {
		context = runtime.default_context()
		context.allocator = virtual.arena_allocator(&catalog.arena)
		context.temp_allocator = context.allocator
		document, err := json.parse(#load("catalog.json"))
		assert(err == nil && wire.decode(document, &catalog.models), "the built-in catalog is not one")
	})
	return catalog.models
}

// The built-in models of one provider, in the catalog's order.
built_in_models_of :: proc(provider: string) -> []Model {
	models := built_in_models()
	first := 0
	for first < len(models) && models[first].provider != provider {
		first += 1
	}
	end := first
	for end < len(models) && models[end].provider == provider {
		end += 1
	}
	return models[first:end]
}

built_in_model :: proc(provider, id: string) -> (model: Model, ok: bool) {
	for candidate in built_in_models_of(provider) {
		if candidate.id == id {
			return candidate, true
		}
	}
	return {}, false
}
