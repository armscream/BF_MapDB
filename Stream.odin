// Engine/src/Modules/BF_MapDB/Stream.odin
//
// Chunk-by-chunk streaming of a persistent Map_DB_Document into the runtime
// BF_ECS world:
//
//   .bmap -> bmap_load_from_file -> Map_DB_Document -> Map_DB_Streamer -> World
//
// A single streamer is owned per world. All APIs are expected to run on the
// world owner thread; the runtime scheduler replays command-buffer mutations
// as needed.

package BF_MapDB

import "core:log"
import "base:runtime"
import mth "../../Core/BF_Math"
import Core "../../Core"
import ECS "../BF_ECS"

Map_DB_Streamer_Settings :: struct {
	// 0 inherits Map_DB_Document.metadata.chunk_size. The world chunk index
	// must already be initialised; a mismatch surfaces as a failed stream call
	// rather than partial state.
	chunk_size:         f32,
	// Mark each streamed chunk Active + Visible as soon as its entities spawn.
	// Set false for tests / editor previews that drive activation themselves.
	auto_activate:      bool,
	// Require the world chunk index to already match `chunk_size`.
	require_chunk_size: bool,
}

MAP_DB_STREAMER_DEFAULT_SETTINGS :: Map_DB_Streamer_Settings {
	chunk_size         = 0,
	auto_activate      = true,
	require_chunk_size = false,
}

// Streaming state relative to the runtime world, independent from the chunk
// index's own Chunk_Runtime_State.
Map_DB_Stream_State :: enum u8 {
	Unstreamed, // no entities exist for this chunk yet
	Loading,    // reserved; this implementation is synchronous
	Loaded,     // all entities for this chunk exist in the runtime ECS
	Unloading,  // reserved
	Failed,     // last attempt failed; see map_db_streamer_last_error
}

Map_DB_Stream_Chunk_Record :: struct {
	state:       Map_DB_Stream_State,
	// Map_Entity.entity_index -> runtime Entity, built on stream-in and cleared
	// on stream-out. Read-only while Loaded.
	entities:    map[u32]ECS.Entity,
	// Reverse lookup so the streamer can unstream without re-scanning the world.
	chunk_by_entity: map[ECS.Entity]ECS.Chunk_ID,
}

// One streamer owns a streaming map for one (world, document) pair. The chunk
// map grows lazily as chunks are streamed in.
Map_DB_Streamer :: struct {
	allocator:       runtime.Allocator,
	world:           ^ECS.World,
	doc:             ^Map_DB_Document,
	settings:        Map_DB_Streamer_Settings,
	chunks:          map[ECS.Chunk_ID]Map_DB_Stream_Chunk_Record,
	last_error:      Stream_Error,
	last_error_msg:  string,
	entity_count:    int,
}

Stream_Error :: enum {
	None,
	Bad_Input,           // nil world / doc / streamer
	No_World,            // world chunk index not initialized
	World_Mismatch,      // world's chunk_size does not match streamer / doc
	Unknown_Chunk,       // chunk id is not in Map_DB_Document
	Already_Loaded,      // chunk already streamed in
	Not_Loaded,          // unstream called on a chunk that isn't streamed
	Entity_Capacity,     // ODE table is full (or world over capacity)
	Component_Insert,    // component_add returned a null slot
	No_Bindings,         // required component bindings are missing from the registry
}

Stream_Result :: struct {
	error:   Stream_Error,
	message: string,
	// Entities created or destroyed; 0 for a no-op or failed call.
	entities_touched: int,
}

map_db_streamer_init :: proc(
	streamer: ^Map_DB_Streamer,
	world: ^ECS.World,
	doc: ^Map_DB_Document,
	settings: Map_DB_Streamer_Settings = MAP_DB_STREAMER_DEFAULT_SETTINGS,
	allocator: runtime.Allocator = context.allocator,
) -> bool {
	if streamer == nil do return false
	if world == nil || doc == nil do return false
	if ECS.world_chunk_index(world) == nil do return false

	streamer^ = {}
	streamer.allocator = allocator
	streamer.world     = world
	streamer.doc       = doc
	streamer.settings  = settings
	streamer.chunks    = make(map[ECS.Chunk_ID]Map_DB_Stream_Chunk_Record, allocator)
	streamer.last_error = .None
	return true
}

// Best-effort unstream everything we streamed in.
map_db_streamer_destroy :: proc(streamer: ^Map_DB_Streamer) {
	if streamer == nil do return
	map_db_streamer_unstream_all(streamer)
	for _, &rec in streamer.chunks {
		delete(rec.entities)
		delete(rec.chunk_by_entity)
	}
	delete(streamer.chunks)
	streamer^ = {}
}

// Resolve the add/get/has/remove vtable entries for every built-in component
// the streamer writes. Missing optional bindings are reported through the
// `*_present` flags.
streamer_bindings :: struct {
	// Required.
	transform:         ECS.Component_Binding,
	render_model:      ECS.Component_Binding,
	chunk_membership:  ECS.Component_Binding,
	spatial_state:     ECS.Component_Binding,
	// Optional.
	parent_present:            bool,
	parent:                    ECS.Component_Binding,
	material_override_present: bool,
	material_override:         ECS.Component_Binding,
	spatial_bounds_present:    bool,
	spatial_bounds:            ECS.Component_Binding,
}

streamer_resolve_bindings :: proc(b: ^streamer_bindings, world: ^ECS.World) -> bool {
	if b == nil || world == nil do return false

	b.transform        = binding_lookup(world, ECS.Transform, .Gameplay)
	b.render_model     = binding_lookup(world, ECS.Render_Model, .Gameplay)
	b.chunk_membership = binding_lookup(world, ECS.Chunk_Membership, .Spatial)
	b.spatial_state    = binding_lookup(world, ECS.Spatial_State, .Spatial)

	b.parent = binding_lookup(world, ECS.Parent, .Gameplay)
	b.parent_present = b.parent.table != nil

	b.material_override = binding_lookup(world, ECS.Render_Material_Override, .Gameplay)
	b.material_override_present = b.material_override.table != nil

	b.spatial_bounds = binding_lookup(world, ECS.Spatial_Bounds, .Spatial)
	b.spatial_bounds_present = b.spatial_bounds.table != nil

	if b.transform.table == nil do return false
	if b.render_model.table == nil do return false
	if b.chunk_membership.table == nil do return false
	if b.spatial_state.table == nil do return false
	return true
}

@(private)
binding_lookup :: proc(world: ^ECS.World, $T: typeid, db: ECS.Database_Kind) -> ECS.Component_Binding {
	descriptor := ECS.component_find_by_type(T, &world.registry)
	if descriptor == nil do return {}
	b := ECS.component_binding_find(descriptor, db)
	if b == nil do return {}
	return b^
}

map_db_streamer_chunk_state :: proc(
	streamer: ^Map_DB_Streamer,
	id: ECS.Chunk_ID,
) -> Map_DB_Stream_State {
	if streamer == nil do return .Unstreamed
	rec, ok := streamer.chunks[id]
	if !ok do return .Unstreamed
	return rec.state
}

// Idempotent: re-streaming a Loaded chunk returns Already_Loaded.
map_db_stream_chunk :: proc(
	streamer: ^Map_DB_Streamer,
	id: ECS.Chunk_ID,
) -> Stream_Result {
	if streamer == nil || streamer.world == nil || streamer.doc == nil {
		return stream_fail(streamer, .Bad_Input, "nil streamer / world / doc")
	}

	if id == ECS.CHUNK_INVALID {
		return stream_fail(streamer, .Bad_Input, "CHUNK_INVALID")
	}

	if rec, ok := streamer.chunks[id]; ok && rec.state == .Loaded {
		streamer_set_err(streamer, .Already_Loaded, "chunk already loaded")
		return Stream_Result{error = .Already_Loaded}
	}

	doc_idx := map_db_find_chunk(streamer.doc, id)
	if doc_idx < 0 {
		return stream_fail(streamer, .Unknown_Chunk, "chunk id not in document")
	}
	chunk_record := &streamer.doc.chunks[doc_idx]

	expected_size := streamer.settings.chunk_size
	if expected_size <= 0 do expected_size = streamer.doc.metadata.chunk_size
	idx := ECS.world_chunk_index(streamer.world)
	if idx == nil {
		return stream_fail(streamer, .No_World, "world chunk index not initialized")
	}
	if expected_size > 0 && streamer.settings.require_chunk_size &&
	   idx.settings.chunk_size != expected_size {
		streamer_set_err(streamer, .World_Mismatch, "world chunk_size does not match streamer / doc")
		return Stream_Result{error = .World_Mismatch, message = "world chunk_size mismatch"}
	}

	bindings: streamer_bindings
	if !streamer_resolve_bindings(&bindings, streamer.world) {
		streamer_set_err(streamer, .No_Bindings, "required ECS component bindings missing")
		return Stream_Result{error = .No_Bindings, message = "required component bindings missing"}
	}

	// Registering is idempotent, so an editor that pre-registered the chunk
	// keeps its runtime entry.
	if !ECS.chunk_index_contains(idx, id) {
		size: f32 = idx.settings.chunk_size
		if size <= 0 do size = expected_size
		bounds: mth.AABB
		if chunk_record.bounds.min != chunk_record.bounds.max {
			bounds = chunk_record.bounds
		} else if size > 0 {
			bounds = ECS.chunk_calculate_bounds(id, size)
		} else {
			bounds = mth.AABB{min = -mth.Vec3{1,1,1}, max = mth.Vec3{1,1,1}}
		}
		if ECS.chunk_index_register(idx, id, bounds, chunk_record.flags) == nil {
			return stream_fail(streamer, .Entity_Capacity, "chunk_index_register failed")
		}
	}

	// Allocate the record up front so a mid-chunk failure can be unwound.
	rec := Map_DB_Stream_Chunk_Record {
		state           = .Loading,
		entities        = make(map[u32]ECS.Entity, streamer.allocator),
		chunk_by_entity = make(map[ECS.Entity]ECS.Chunk_ID, streamer.allocator),
	}
	streamer.chunks[id] = rec
	rec_ptr := &streamer.chunks[id]

	spawned := 0
	failed  := false
	for ei in chunk_record.entities {
		doc_entity_idx := map_db_find_entity(streamer.doc, ei)
		if doc_entity_idx < 0 {
			failed = true
			break
		}
		me := &streamer.doc.entities[doc_entity_idx]
		runtime_entity, ok := stream_create_entity_for(streamer, me, id, &bindings)
		if !ok {
			failed = true
			break
		}
		rec_ptr.entities[ei] = runtime_entity
		rec_ptr.chunk_by_entity[runtime_entity] = id
		spawned += 1
	}

	if failed {
		for _, e in rec_ptr.entities {
			stream_destroy_entity_for(streamer, e, &bindings)
		}
		delete(rec_ptr.entities)
		delete(rec_ptr.chunk_by_entity)
		delete_key(&streamer.chunks, id)
		// Leave the chunk registered with the chunk index; unregistering an
		// unknown chunk is cheap enough for the caller to defer.
		return stream_fail(streamer, .Component_Insert, "entity spawn failed mid-chunk")
	}

	rec_ptr.state = .Loaded
	streamer.entity_count += spawned

	if streamer.settings.auto_activate {
		ECS.chunk_index_set_state(idx, id, .Active)
		ECS.chunk_index_toggle_state(idx, id, .Loaded, true)
		ECS.chunk_index_toggle_state(idx, id, .Active, true)
		ECS.chunk_index_toggle_state(idx, id, .Visible, true)
	} else {
		ECS.chunk_index_set_state(idx, id, .Loaded)
		ECS.chunk_index_toggle_state(idx, id, .Loaded, true)
	}

	streamer.last_error = .None
	log.debugf(
		"[MapDB.Streamer] streamed chunk %016X (%d entities) into world",
		u64(id), spawned,
	)
	return Stream_Result{entities_touched = spawned}
}

// Destroys every runtime entity that was created for the chunk, unregisters it
// from the world chunk index and drops the streamer record.
map_db_unstream_chunk :: proc(
	streamer: ^Map_DB_Streamer,
	id: ECS.Chunk_ID,
) -> Stream_Result {
	if streamer == nil {
		return Stream_Result{error = .Bad_Input}
	}
	if id == ECS.CHUNK_INVALID {
		streamer_set_err(streamer, .Bad_Input, "CHUNK_INVALID")
		return Stream_Result{error = .Bad_Input}
	}
	rec, ok := streamer.chunks[id]
	if !ok || rec.state != .Loaded {
		streamer_set_err(streamer, .Not_Loaded, "chunk not loaded")
		return Stream_Result{error = .Not_Loaded}
	}

	bindings: streamer_bindings
	_ = streamer_resolve_bindings(&bindings, streamer.world)

	destroyed := 0
	for _, e in rec.entities {
		stream_destroy_entity_for(streamer, e, &bindings)
		destroyed += 1
	}
	streamer.entity_count -= destroyed

	if idx := ECS.world_chunk_index(streamer.world); idx != nil {
		ECS.chunk_index_unregister(idx, id)
	}

	delete(rec.entities)
	delete(rec.chunk_by_entity)
	delete_key(&streamer.chunks, id)

	streamer.last_error = .None
	log.debugf(
		"[MapDB.Streamer] unstreamed chunk %016X (%d entities)",
		u64(id), destroyed,
	)
	return Stream_Result{entities_touched = destroyed}
}

map_db_streamer_unstream_all :: proc(streamer: ^Map_DB_Streamer) -> int {
	if streamer == nil do return 0
	// Copy chunk ids so the map can be mutated while iterating.
	ids := make([dynamic]ECS.Chunk_ID, 0, len(streamer.chunks), streamer.allocator)
	defer delete(ids)
	for id, rec in streamer.chunks {
		if rec.state == .Loaded do append(&ids, id)
	}
	destroyed := 0
	for id in ids {
		r := map_db_unstream_chunk(streamer, id)
		destroyed += r.entities_touched
	}
	return destroyed
}

map_db_streamer_stream_all :: proc(streamer: ^Map_DB_Streamer) -> Stream_Result {
	result: Stream_Result
	if streamer == nil {
		return Stream_Result{error = .Bad_Input}
	}
	if len(streamer.doc.chunks) == 0 {
		return Stream_Result{message = "document has no chunks"}
	}
	for &c in streamer.doc.chunks {
		if rec, ok := streamer.chunks[c.id]; ok && rec.state == .Loaded do continue
		r := map_db_stream_chunk(streamer, c.id)
		if r.error != .None {
			return Stream_Result{error = r.error, message = r.message}
		}
		result.entities_touched += r.entities_touched
	}
	return result
}

// Number of chunks currently in the Loaded state.
map_db_streamer_chunk_count :: #force_inline proc(streamer: ^Map_DB_Streamer) -> int {
	if streamer == nil do return 0
	n := 0
	for _, rec in streamer.chunks {
		if rec.state == .Loaded do n += 1
	}
	return n
}

map_db_streamer_entity_count :: #force_inline proc(streamer: ^Map_DB_Streamer) -> int {
	if streamer == nil do return 0
	return streamer.entity_count
}

// Returns the runtime entity for a persistent Map_Entity.entity_index, or
// ENTITY_INVALID when its chunk is not streamed.
map_db_streamer_lookup :: proc(
	streamer: ^Map_DB_Streamer,
	doc_entity_index: u32,
) -> ECS.Entity {
	if streamer == nil do return ECS.ENTITY_INVALID
	doc_idx := map_db_find_entity(streamer.doc, doc_entity_index)
	if doc_idx < 0 do return ECS.ENTITY_INVALID
	chunk_id := streamer.doc.entities[doc_idx].chunk
	if chunk_id == ECS.CHUNK_INVALID do return ECS.ENTITY_INVALID
	rec, found := streamer.chunks[chunk_id]
	if !found do return ECS.ENTITY_INVALID
	e, has := rec.entities[doc_entity_index]
	if !has do return ECS.ENTITY_INVALID
	return e
}

// Reconcile one loaded chunk in place instead of tearing it down: stayed
// entities are refreshed, departed entities destroyed, arrivals created. A drag
// therefore keeps runtime handles stable, which is what stopped whole subtrees
// collapsing when a child chunk was restreamed before its parent. Parent links
// are repaired afterwards by map_db_streamer_relink_chunk. Returns false when
// the document no longer contains the chunk (unstream it).
map_db_streamer_sync_chunk :: proc(
	streamer: ^Map_DB_Streamer,
	id: ECS.Chunk_ID,
) -> bool {
	if streamer == nil || streamer.world == nil || streamer.doc == nil do return true
	rec, loaded := streamer.chunks[id]
	if !loaded || rec.state != .Loaded do return true

	doc_idx := map_db_find_chunk(streamer.doc, id)
	if doc_idx < 0 do return false

	bindings: streamer_bindings
	if !streamer_resolve_bindings(&bindings, streamer.world) do return true
	chunk_record := &streamer.doc.chunks[doc_idx]
	rec_ptr := &streamer.chunks[id]

	// Collect stale entities first so the map is not mutated while iterated.
	// A membership set makes this O(loaded + chunk_size) instead of the previous
	// O(loaded * chunk_size) nested scan.
	present := make(map[u32]struct{}, len(chunk_record.entities), streamer.allocator)
	defer delete(present)
	for dei in chunk_record.entities do present[dei] = {}

	stale := make([dynamic]u32, 0, len(rec_ptr.entities), streamer.allocator)
	for ei in rec_ptr.entities {
		if _, ok := present[ei]; !ok do append(&stale, ei)
	}
	for ei in stale {
		if e, has := rec_ptr.entities[ei]; has {
			stream_destroy_entity_for(streamer, e, &bindings)
			delete_key(&rec_ptr.entities, ei)
			delete_key(&rec_ptr.chunk_by_entity, e)
			streamer.entity_count -= 1
		}
	}
	delete(stale)

	// Create or refresh the entities that still live in this chunk.
	for ei in chunk_record.entities {
		doc_entity_idx := map_db_find_entity(streamer.doc, ei)
		if doc_entity_idx < 0 do continue
		me := &streamer.doc.entities[doc_entity_idx]
		if e, exists := rec_ptr.entities[ei]; exists {
			stream_update_entity_for(me, e, &bindings)
			continue
		}
		e, ok := stream_create_entity_for(streamer, me, id, &bindings)
		if !ok do continue
		rec_ptr.entities[ei] = e
		rec_ptr.chunk_by_entity[e] = id
		streamer.entity_count += 1
	}
	return true
}

// Repair parent links after streaming / syncing, which builds entities in
// arbitrary order. Transforms are untouched: they already carry the document's
// world matrix.
map_db_streamer_relink_chunk :: proc(streamer: ^Map_DB_Streamer, id: ECS.Chunk_ID) {
	if streamer == nil || streamer.world == nil || streamer.doc == nil do return
	rec, loaded := streamer.chunks[id]
	if !loaded || rec.state != .Loaded do return
	doc_idx := map_db_find_chunk(streamer.doc, id)
	if doc_idx < 0 do return

	bindings: streamer_bindings
	if !streamer_resolve_bindings(&bindings, streamer.world) do return
	if !bindings.parent_present || bindings.parent.get == nil do return

	for ei, e in rec.entities {
		doc_entity_idx := map_db_find_entity(streamer.doc, ei)
		if doc_entity_idx < 0 do continue
		me := &streamer.doc.entities[doc_entity_idx]

		desired := ECS.ENTITY_INVALID
		if me.parent >= 0 {
			desired = map_db_streamer_lookup(streamer, u32(me.parent))
		}

		raw := bindings.parent.get(bindings.parent.table, e)
		if desired == ECS.ENTITY_INVALID {
			if raw != nil do _ = bindings.parent.remove(bindings.parent.table, e)
			continue
		}
		if raw != nil {
			parent := cast(^ECS.Parent)raw
			parent.entity = desired
		} else if slot, ok := typed_add(&bindings.parent, e); ok {
			parent := cast(^ECS.Parent)slot
			parent.entity = desired
		}
	}
}

// stream_update_entity_for mirrors a persistent entity onto the runtime
// components of an already-resident entity.
@(private)
stream_update_entity_for :: proc(
	me: ^Map_Entity,
	entity: ECS.Entity,
	b: ^streamer_bindings,
) {
	if me.has_transform && b.transform.get != nil {
		if raw := b.transform.get(b.transform.table, entity); raw != nil {
			t := cast(^ECS.Transform)raw
			t.local = me.transform
			if me.has_world {
				t.previous_world = t.world
				t.world = me.world
				t.dirty = false
			} else {
				t.dirty = true
			}
		}
	}

	if me.has_bounds && b.spatial_bounds_present && b.spatial_bounds.get != nil {
		if raw := b.spatial_bounds.get(b.spatial_bounds.table, entity); raw != nil {
			sb := cast(^ECS.Spatial_Bounds)raw
			sb.local = me.bounds.local
			sb.world = me.bounds.world
		}
	}
}

@(private)
stream_create_entity_for :: proc(
	streamer: ^Map_DB_Streamer,
	me: ^Map_Entity,
	chunk: ECS.Chunk_ID,
	b: ^streamer_bindings,
) -> (ECS.Entity, bool) {
	entity := ECS.world_create_entity(streamer.world)
	if entity == ECS.ENTITY_INVALID do return ECS.ENTITY_INVALID, false
	chunk_id := me.has_chunk ? me.chunk : chunk

	if me.has_transform {
		slot, ok := typed_add(&b.transform, entity)
		if !ok do return entity, false
		t := cast(^ECS.Transform)slot
		t.local = me.transform
		if me.has_world {
			t.world = me.world
			t.previous_world = me.world
			t.dirty = false
		} else {
			t.dirty = true
		}
	}

	if me.parent >= 0 && b.parent_present {
		if parent_entity := map_db_streamer_lookup(streamer, u32(me.parent));
		   parent_entity != ECS.ENTITY_INVALID {
			if slot, ok := typed_add(&b.parent, entity); ok {
				parent_ref := cast(^ECS.Parent)slot
				parent_ref.entity = parent_entity
			}
		}
	}

	if me.has_render_model {
		slot, ok := typed_add(&b.render_model, entity)
		if !ok do return entity, false
		rm := cast(^ECS.Render_Model)slot
		rm.flags = me.render_model.flags
		if len(me.render_model.model_source) > 0 {
			rm.model.id   = map_db_find_asset(streamer.doc, me.render_model.model_source, .Model)
			rm.model.type = .Model
		} else {
			rm.model.id   = Core.ASSET_INVALID
			rm.model.type = .Unknown
		}
	}

	// ODE tables allow one component per entity per table, so a multi-slot
	// entity falls back to a single runtime override (slot 0). The full list
	// stays on the persistent Map_Entity.
	if b.material_override_present {
		for src in me.render_model.materials {
			if len(src) == 0 do continue
			slot, ok := typed_add(&b.material_override, entity)
			if !ok do return entity, false
			ov := cast(^ECS.Render_Material_Override)slot
			ov.material.id   = map_db_find_asset(streamer.doc, src, .Material)
			ov.material.type = .Material
			ov.slot          = 0
			break
		}
	}

	{
		slot, ok := typed_add(&b.chunk_membership, entity)
		if !ok do return entity, false
		cm := cast(^ECS.Chunk_Membership)slot
		cm.chunk = chunk_id
	}

	if b.spatial_bounds_present && me.has_bounds {
		slot, ok := typed_add(&b.spatial_bounds, entity)
		if !ok do return entity, false
		sb := cast(^ECS.Spatial_Bounds)slot
		sb.local = me.bounds.local
		sb.world = me.bounds.world
	}

	if slot, ok := typed_add(&b.spatial_state, entity); ok {
		ss := cast(^ECS.Spatial_State)slot
		ss.flags = me.has_spatial_state ? me.spatial_state.flags : ECS.Spatial_Flags{}
	} else {
		return entity, false
	}

	// Has to happen after the entity exists and the chunk is registered.
	if idx := ECS.world_chunk_index(streamer.world); idx != nil {
		if !ECS.chunk_index_set_entity_chunk(idx, entity, chunk_id) {
			return entity, false
		}
	}

	return entity, true
}

@(private)
stream_destroy_entity_for :: proc(
	streamer: ^Map_DB_Streamer,
	entity: ECS.Entity,
	b: ^streamer_bindings,
) {
	// Chunk_Membership must be cleared before the entity is destroyed so the
	// chunk index's reverse map does not retain a stale reference.
	idx := ECS.world_chunk_index(streamer.world)
	if idx != nil {
		ECS.chunk_index_clear_entity(idx, entity)
	}

	if b.transform.table != nil        do b.transform.remove(b.transform.table, entity)
	if b.parent.table != nil           do b.parent.remove(b.parent.table, entity)
	if b.render_model.table != nil     do b.render_model.remove(b.render_model.table, entity)
	if b.material_override.table != nil {
		_ = b.material_override.remove(b.material_override.table, entity)
	}
	if b.chunk_membership.table != nil do b.chunk_membership.remove(b.chunk_membership.table, entity)
	if b.spatial_bounds.table != nil   do b.spatial_bounds.remove(b.spatial_bounds.table, entity)
	if b.spatial_state.table != nil    do b.spatial_state.remove(b.spatial_state.table, entity)

	destroy_target := entity
	_ = ECS.world_destroy_entity(streamer.world, &destroy_target)
}

@(private)
typed_add :: proc(
	binding: ^ECS.Component_Binding,
	entity: ECS.Entity,
) -> (rawptr, bool) {
	if binding.table == nil || binding.add == nil do return nil, false
	slot := binding.add(binding.table, entity)
	if slot == nil do return nil, false
	return slot, true
}

@(private)
streamer_set_err :: proc(
	streamer: ^Map_DB_Streamer,
	err: Stream_Error,
	msg: string,
) {
	if streamer == nil do return
	streamer.last_error = err
	streamer.last_error_msg = msg
}

@(private)
stream_fail :: proc(streamer: ^Map_DB_Streamer, err: Stream_Error, msg: string) -> Stream_Result {
	streamer_set_err(streamer, err, msg)
	return Stream_Result{error = err, message = msg}
}