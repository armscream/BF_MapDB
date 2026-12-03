// Engine/src/Modules/BF_MapDB/tests_import_ownership.odin
//
// §4.5: the GLTF importer must copy every string it keeps into the document
// arena, so the Map_DB stays valid after the GLTF_Document is destroyed.
package BF_MapDB

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(test)
import_clones_strings_out_of_the_gltf_document :: proc(t: ^testing.T) {
	// The GLTF document lives in a fixed arena we can scrub afterwards; the
	// Map_DB lives in a separate growing arena.
	gltf_buf := make([]byte, 1 << 16)
	defer delete(gltf_buf)
	gltf_arena: mem.Arena
	mem.arena_init(&gltf_arena, gltf_buf)
	gltf_alloc := mem.arena_allocator(&gltf_arena)

	doc_arena: virtual.Arena
	if err := virtual.arena_init_growing(&doc_arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&doc_arena)
	doc_alloc := virtual.arena_allocator(&doc_arena)

	gd: GLTF_Document
	gltf_document_init(&gd, gltf_alloc)
	gd.source_path   = strings.clone("barrel.gltf", gltf_alloc)
	gd.source_format = .GLTF_JSON
	gd.default_scene = 0

	prev_allocator := context.allocator
	context.allocator = gltf_alloc
	{
		scene: GLTF_Scene
		append(&scene.nodes, 0)
		append(&gd.scenes, scene)

		node := GLTF_Node {
			name     = strings.clone("Mesh Node", gltf_alloc),
			mesh     = 0,
			scale    = {1, 1, 1},
			rotation = {0, 0, 0, 1},
		}
		append(&gd.nodes, node)

		mesh := GLTF_Mesh{name = strings.clone("Barrel Mesh", gltf_alloc)}
		append(&mesh.primitives, GLTF_Primitive{})
		append(&gd.meshes, mesh)
	}
	context.allocator = prev_allocator

	settings := IMPORT_DEFAULT_SETTINGS
	settings.generator         = strings.clone("test-generator", gltf_alloc)
	settings.generator_version = strings.clone("9.9.9", gltf_alloc)

	doc := Map_DB_Document{allocator = doc_alloc}
	map_db_init(&doc, doc_alloc)
	defer map_db_destroy(&doc)

	imp := map_db_import_gltf(&doc, &gd, settings)
	testing.expect_value(t, imp.error, Import_Error.None)
	if imp.error != .None do return

	testing.expect_value(t, len(doc.entities), 1)
	if len(doc.entities) != 1 do return

	testing.expect_value(t, doc.entities[0].name, "Mesh Node")
	testing.expect_value(t, doc.entities[0].render_model.model_source, "models/Barrel_Mesh.bmodel")
	testing.expect_value(t, doc.metadata.source_path, "barrel.gltf")
	testing.expect_value(t, doc.metadata.generator, "test-generator")
	testing.expect_value(t, len(doc.chunks), 1)
	if len(doc.chunks) == 1 {
		testing.expect(t, strings.has_prefix(doc.chunks[0].name, "chunk_"))
	}

	// Destroy the GLTF document (arena frees are no-ops) and then scrub its
	// backing memory. Any string the document borrowed is now 0xAA garbage.
	context.allocator = gltf_alloc
	gltf_document_destroy(&gd)
	context.allocator = prev_allocator
	for &b in gltf_buf do b = 0xAA

	testing.expect_value(t, doc.entities[0].name, "Mesh Node")
	testing.expect_value(t, doc.entities[0].render_model.model_source, "models/Barrel_Mesh.bmodel")
	testing.expect_value(t, doc.metadata.source_path, "barrel.gltf")
	testing.expect_value(t, doc.metadata.generator, "test-generator")
	testing.expect_value(t, doc.metadata.generator_version, "9.9.9")
	if len(doc.chunks) == 1 {
		testing.expect(t, strings.has_prefix(doc.chunks[0].name, "chunk_"))
	}
}
