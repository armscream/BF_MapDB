// BF_MapDB/tests_stream_large_scene.odin
//
// Stage 12 large-scene residency check: a document with many chunks streams
// into the ECS, unloads half of them, and streams them back. The runtime must
// create and destroy exactly one entity per persistent entity and keep the
// streamer / chunk-index bookkeeping consistent throughout.

package BF_MapDB

import "core:testing"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"

@(test)
import_instance_flags_use_the_dynamic_name_prefix :: proc(t: ^testing.T) {
	// BF_MapDB has no per-node static/dynamic metadata channel, so the
	// synthetic large-scene generator encodes it in the node name. Keep the
	// convention pinned: dynamic_* / dyn_* are dynamic, everything else is
	// the historical static/visible default.
	dynamic_flags := import_instance_flags("dynamic_17")
	testing.expect(t, .Dynamic in dynamic_flags)
	testing.expect(t, .Visible in dynamic_flags)
	testing.expect(t, .Static not_in dynamic_flags)

	dyn_flags := import_instance_flags("dyn_3")
	testing.expect(t, .Dynamic in dyn_flags)

	static_flags := import_instance_flags("static_0")
	testing.expect(t, .Static in static_flags)
	testing.expect(t, .Visible in static_flags)
	testing.expect(t, .Dynamic not_in static_flags)

	// Ordinary asset names must keep the old behaviour.
	plain_flags := import_instance_flags("Cube_001_Windows_0")
	testing.expect(t, .Static in plain_flags)
}

@(test)
stream_cycle_tracks_many_chunks_entering_and_leaving_residency :: proc(t: ^testing.T) {
	CHUNKS_X := 8
	CHUNKS_Z := 8
	PER_CHUNK := 32
	CHUNK_SIZE := f32(64.0)
	TOTAL_CHUNKS := CHUNKS_X * CHUNKS_Z
	TOTAL_ENTITIES := TOTAL_CHUNKS * PER_CHUNK

	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 8192
	settings.builtin_capacity = 8192
	chunk_settings := ECS.CHUNK_INDEX_DEFAULT_SETTINGS
	chunk_settings.chunk_size = CHUNK_SIZE
	chunk_settings.initial_capacity = TOTAL_CHUNKS + 8
	settings.chunk_index = &chunk_settings

	world := ECS.world_create(settings)
	if world == nil {
		testing.fail(t)
		return
	}
	defer ECS.world_destroy(world)

	doc: Map_DB_Document
	map_db_init(&doc)
	defer map_db_destroy(&doc)
	doc.metadata.name = "large_scene_test"
	doc.metadata.chunk_size = CHUNK_SIZE
	_ = map_db_register_asset(&doc, "models/large_box.bmodel", .Model)

	chunk_ids := make([dynamic]ECS.Chunk_ID, 0, TOTAL_CHUNKS, context.temp_allocator)
	defer delete(chunk_ids)

	entity_index: u32 = 0
	for z in 0 ..< CHUNKS_Z {
		for x in 0 ..< CHUNKS_X {
			position := mth.Vec3 {
				f32(x) * CHUNK_SIZE + CHUNK_SIZE * 0.5,
				0,
				f32(z) * CHUNK_SIZE + CHUNK_SIZE * 0.5,
			}
			id := ECS.chunk_calculate_from_position(position, CHUNK_SIZE)
			append(&chunk_ids, id)

			chunk := Map_Chunk {
				id     = id,
				bounds = ECS.chunk_calculate_bounds(id, CHUNK_SIZE),
				flags  = {.Streamable},
			}
			for n in 0 ..< PER_CHUNK {
				if int(entity_index) >= TOTAL_ENTITIES do break
				e := Map_Entity {
					entity_index       = entity_index,
					kind               = .Mesh_Instance,
					parent             = -1,
					has_transform      = true,
					has_world          = true,
					world              = mth.MAT4_IDENTITY,
					has_render_model   = true,
					has_chunk          = true,
					chunk              = id,
					has_spatial_state  = true,
				}
				e.transform.position = position + mth.Vec3{f32(n) * 0.25, 0, 0}
				e.render_model.model_source = "models/large_box.bmodel"
				e.render_model.flags = {.Static, .Visible}
				e.spatial_state.flags = {.Active, .Visible}

				doc.entity_by_index[e.entity_index] = len(doc.entities)
				append(&chunk.entities, e.entity_index)
				append(&doc.entities, e)
				entity_index += 1
			}
			append(&doc.chunks, chunk)
		}
	}

	testing.expect_value(t, len(doc.chunks), TOTAL_CHUNKS)
	testing.expect_value(t, len(doc.entities), TOTAL_ENTITIES)

	streamer: Map_DB_Streamer
	ok := map_db_streamer_init(&streamer, world, &doc, {chunk_size = CHUNK_SIZE, auto_activate = true})
	testing.expect(t, ok)
	if !ok do return
	defer map_db_streamer_destroy(&streamer)

	res := map_db_streamer_stream_all(&streamer)
	testing.expect_value(t, res.error, Stream_Error.None)
	testing.expect_value(t, map_db_streamer_chunk_count(&streamer), TOTAL_CHUNKS)
	testing.expect_value(t, map_db_streamer_entity_count(&streamer), TOTAL_ENTITIES)

	// Unload every other chunk. Each unload must destroy exactly its
	// PER_CHUNK entities and unregister the chunk from the ECS chunk index.
	for i in 0 ..< TOTAL_CHUNKS {
		if i % 2 != 0 do continue
		r := map_db_unstream_chunk(&streamer, chunk_ids[i])
		testing.expect_value(t, r.error, Stream_Error.None)
		testing.expect_value(t, r.entities_touched, PER_CHUNK)
	}
	testing.expect_value(t, map_db_streamer_chunk_count(&streamer), TOTAL_CHUNKS / 2)
	testing.expect_value(t, map_db_streamer_entity_count(&streamer), TOTAL_ENTITIES / 2)

	// Re-enter residency. The streamer must be able to recreate the chunks
	// that were dropped, exactly once each.
	for i in 0 ..< TOTAL_CHUNKS {
		if i % 2 != 0 do continue
		r := map_db_stream_chunk(&streamer, chunk_ids[i])
		testing.expect_value(t, r.error, Stream_Error.None)
		testing.expect_value(t, r.entities_touched, PER_CHUNK)
	}
	testing.expect_value(t, map_db_streamer_chunk_count(&streamer), TOTAL_CHUNKS)
	testing.expect_value(t, map_db_streamer_entity_count(&streamer), TOTAL_ENTITIES)
}
