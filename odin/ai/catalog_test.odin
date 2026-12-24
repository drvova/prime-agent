package ai

import "core:testing"

import "pa:json"
import "pa:wire"

// Every fact of the file is read, and a provider's models are in one place, where
// `built_in_models_of` looks for them.
@(test)
the_built_in_catalog_is_read_whole :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	models := built_in_models()
	document, _ := json.parse(#load("catalog.json"))
	testing.expect(t, json.equal(wire.encode(models), document))
	providers: map[string]bool
	for model, i in models {
		if i > 0 && model.provider == models[i - 1].provider {
			continue
		}
		testing.expectf(t, !providers[model.provider], "%s is there twice", model.provider)
		providers[model.provider] = true
	}
	first := models[0]
	found, ok := built_in_model(first.provider, first.id)
	testing.expect(t, ok && found.name == first.name)
	_, ok = built_in_model(first.provider, "no such model")
	testing.expect(t, !ok)
	testing.expect_value(t, len(built_in_models_of("no such provider")), 0)
}
