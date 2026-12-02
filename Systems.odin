// Engine/src/Modules/BF_MapDB/Systems.odin
//
// Per-frame DAG systems. `register_mapdb_systems` runs from module_activate and
// adds `mapdb_stream_lifecycle_step` at .PreUpdate.

package BF_MapDB

import "core:log"
import Core "../../Core"
import ECS "../BF_ECS"

// Same robustness contract as register_mapdb_service: static-link builds must
// still compile when no registration API exists.
register_mapdb_systems :: proc(ctx: ^Core.Lib_Context) -> bool {
	if ctx == nil do return false

	api_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_COMPONENT_REGISTRATION,
		Core.COMPONENT_REGISTRATION_API_VERSION,
	)
	if api_raw == nil {
		log.info("[MapDB] no component_registration interface; system registration skipped")
		return false
	}
	api := cast(^Core.Component_Registration_API)api_raw

	reg := Core.System_Registration {
		name    = "BF_MapDB.StreamChunks",
		execute = mapdb_stream_lifecycle_step,
		info    = Core.System_Info{stage = .PreUpdate},
	}
	if !api.add_system(ctx, reg) {
		log.error("[MapDB] failed to register StreamChunks system")
		return false
	}
	log.info("[MapDB] registered System: BF_MapDB.StreamChunks (.PreUpdate)")
	return true
}

// Runs once per frame at .PreUpdate.
mapdb_stream_lifecycle_step :: proc(raw_ctx: rawptr) {
	_ = raw_ctx
	r, ok := mapdb_runtime()
	if !ok || r == nil do return

	if !r.has_map || r.streamer == nil {
		mapdb_last_frame_chunk_count = 0
		mapdb_last_frame_entity_count = 0
		return
	}

	// Reconcile chunks the editor mutated since the last tick: in place when the
	// entity set allows it, otherwise unstream + restream. Moving an object then
	// never destroys entities that stayed put.
	if len(r.dirty_chunks) > 0 {
		ids := make([dynamic]ECS.Chunk_ID, 0, len(r.dirty_chunks), r.allocator)
		for id, _ in r.dirty_chunks do append(&ids, id)
		clear(&r.dirty_chunks)

		restream := make([dynamic]ECS.Chunk_ID, 0, len(ids), r.allocator)
		for id in ids {
			if map_db_streamer_chunk_state(r.streamer, id) != .Loaded do continue
			if !map_db_streamer_sync_chunk(r.streamer, id) do append(&restream, id)
		}
		for id in restream {
			if map_db_streamer_chunk_state(r.streamer, id) != .Loaded do continue
			_ = map_db_unstream_chunk(r.streamer, id)
			if map_db_find_chunk(&r.doc, id) >= 0 {
				_ = map_db_stream_chunk(r.streamer, id)
			}
		}

		// Reparent after every chunk has its final entity handles: streaming order
		// can leave a child pointing at a parent rebuilt in a later chunk.
		for id in ids {
			map_db_streamer_relink_chunk(r.streamer, id)
		}
		delete(restream)
		delete(ids)
	}

	chunks := map_db_streamer_chunk_count(r.streamer)
	entities := map_db_streamer_entity_count(r.streamer)

	mapdb_last_frame_chunk_count  = chunks
	mapdb_last_frame_entity_count = entities
}

// Read by tests, the editor and the runtime status overlay; updated every frame
// by mapdb_stream_lifecycle_step.

mapdb_last_frame_chunk_count:  int
mapdb_last_frame_entity_count: int

// mapdb_stream_diagnostics is a tiny POD the SDK exposes.
Map_DB_Stream_Diagnostics :: struct {
	chunks_streamed:  int,
	entities_streamed: int,
}

// Latest per-frame counter values. Safe on the main thread between DAG wait()
// and the present hook.
mapdb_snapshot_stream_diagnostics :: proc() -> Map_DB_Stream_Diagnostics {
	return Map_DB_Stream_Diagnostics{
		chunks_streamed   = mapdb_last_frame_chunk_count,
		entities_streamed = mapdb_last_frame_entity_count,
	}
}
