// Engine/src/Modules/BF_MapDB/Mutation.odin
//
// Document mutation for the editor. Entity identity is `entity_index`; the
// document's `parent` / `children` fields hold slot indices because that is what
// the HIERARCHY section serializes. Every helper leaves `entity_by_index`, the
// hierarchy and chunk membership consistent before returning.
//
// Changed chunk ids are recorded in the caller's dirty set; the runtime drains
// it at .PreUpdate and restreams affected loaded chunks. Pass nil to skip that.
package BF_MapDB

import "base:runtime"
import "core:fmt"
import "core:math"
import mth "../../Core/BF_Math"
import Core "../../Core"
import ECS "../BF_ECS"

// One removed entity kept alive for undo. The value is a shallow copy: strings
// and nested arrays still point into the document arena, which stays valid until
// the map is released.
Detached_Record :: struct {
	entity:        Map_Entity,
	has_parent:    bool,
	parent_entity: u32,
}

map_db_mutation_add :: proc(
	doc: ^Map_DB_Document,
	desc: Core.Map_DB_Entity_Desc,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> (result: Map_DB_Service_Result, entity_index: u32) {
	if doc == nil do return err_result(.Invalid_Argument, "nil document"), 0

	parent_slot, res := mutation_parent_slot(doc, desc)
	if res.error != .None do return res, 0

	entity_index = mutation_allocate_entity_index(doc)
	return mutation_insert(doc, entity_index, parent_slot, desc, dirty), entity_index
}

// map_db_mutation_add_at recreates an entity with a caller-chosen index. Redo
// needs the identity to stay stable for commands that follow it.
map_db_mutation_add_at :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	desc: Core.Map_DB_Entity_Desc,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> Map_DB_Service_Result {
	if doc == nil do return err_result(.Invalid_Argument, "nil document")
	if _, exists := doc.entity_by_index[entity_index]; exists {
		return err_result(.Invalid_Argument, "entity index is already in use")
	}

	parent_slot, res := mutation_parent_slot(doc, desc)
	if res.error != .None do return res

	mutation_release_free_index(doc, entity_index)

	return mutation_insert(doc, entity_index, parent_slot, desc, dirty)
}

@(private)
mutation_insert :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	parent_slot: int,
	desc: Core.Map_DB_Entity_Desc,
	dirty: ^map[ECS.Chunk_ID]bool,
) -> Map_DB_Service_Result {
	local := ECS.Transform_Local {
		position = {0, 0, 0},
		rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
		scale    = {1, 1, 1},
	}
	if desc.has_transform {
		local.position = desc.transform.position
		local.rotation = desc.transform.rotation
		local.scale    = desc.transform.scale
	}

	e := Map_Entity {
		entity_index      = entity_index,
		kind              = .Node,
		parent            = parent_slot,
		transform         = local,
		has_transform     = true,
		has_spatial_state = true,
		// Editor-placed entities render by default; extraction hides entities
		// whose Spatial_State lacks Visible.
		spatial_state     = ECS.Spatial_State{flags = {.Active, .Visible}},
	}
	if len(desc.name) > 0 {
		e.name = strings_clone_to(desc.name, doc.allocator)
	}
	if desc.render_model.has_model && len(desc.render_model.source) > 0 {
		e.kind             = .Mesh_Instance
		e.has_render_model = true
		e.render_model.flags = {.Static, .Visible}
		e.render_model.model_source = strings_clone_to(desc.render_model.source, doc.allocator)
		// Register so the streamer can resolve an Asset_ID; the source was just
		// cloned into the arena, so the document entry can borrow it.
		_ = map_db_intern_asset(doc, e.render_model.model_source, .Model, e.name)
	}

	slot := len(doc.entities)
	append(&doc.entities, e)
	doc.entity_by_index[entity_index] = slot

	if parent_slot >= 0 {
		mutation_bind_allocator(&doc.entities[parent_slot].children, doc.allocator)
		append(&doc.entities[parent_slot].children, slot)
	}

	mutation_recompute_world_subtree(doc, slot, dirty)
	return ok_result()
}

// map_db_mutation_get reads the fields the editor needs for undo records.
map_db_mutation_get :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	out: ^Core.Map_DB_Entity_Info,
) -> Map_DB_Service_Result {
	if doc == nil || out == nil do return err_result(.Invalid_Argument, "nil document or output")
	slot := map_db_find_entity(doc, entity_index)
	if slot < 0 do return err_result(.Not_Found, "entity not found")

	e := &doc.entities[slot]
	out^ = {
		entity_index  = e.entity_index,
		transform     = {
			position = e.transform.position,
			rotation = e.transform.rotation,
			scale    = e.transform.scale,
		},
		has_transform = e.has_transform,
	}
	if len(e.name) > 0 {
		out.name        = raw_data(e.name)
		out.name_length = u32(len(e.name))
	}
	if e.parent >= 0 && e.parent < len(doc.entities) {
		out.parent     = doc.entities[e.parent].entity_index
		out.has_parent = true
	}
	if e.has_world {
		out.has_world      = true
		position, rotation, scale := mth.mat4_decompose_trs(e.world)
		out.world_position = position
		out.world_rotation = rotation
		out.world_scale    = scale
	}
	if e.has_render_model && len(e.render_model.model_source) > 0 {
		out.has_render_model = true
		out.model            = raw_data(e.render_model.model_source)
		out.model_length     = u32(len(e.render_model.model_source))
	}
	if e.has_chunk {
		out.has_chunk = true
		out.chunk_id  = u64(e.chunk)
	}
	return ok_result()
}

// map_db_mutation_roots writes root entity indices into `out`, up to
// `capacity`, and returns the total root count. `out` may be nil to query it.
map_db_mutation_roots :: proc(doc: ^Map_DB_Document, out: [^]u32, capacity: u32) -> u32 {
	if doc == nil do return 0
	total := u32(0)
	for &e in doc.entities {
		if e.parent >= 0 do continue
		if total < capacity && out != nil do out[total] = e.entity_index
		total += 1
	}
	return total
}

// map_db_mutation_children writes child indices in document order.
map_db_mutation_children :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	out: [^]u32,
	capacity: u32,
) -> u32 {
	if doc == nil do return 0
	slot := map_db_find_entity(doc, entity_index)
	if slot < 0 do return 0

	total := u32(0)
	for kid_slot in doc.entities[slot].children {
		if kid_slot < 0 || kid_slot >= len(doc.entities) do continue
		if total < capacity && out != nil do out[total] = doc.entities[kid_slot].entity_index
		total += 1
	}
	return total
}


// map_db_mutation_pick_ray is the CPU picking path: ray versus a sphere at each
// mesh entity's world position, nearest hit wins. `max_distance <= 0` is
// unbounded. Meshless parent nodes are selected through the Folder Tree instead.
map_db_mutation_pick_ray :: proc(
	doc: ^Map_DB_Document,
	origin: [3]f32,
	direction: [3]f32,
	max_distance: f32,
) -> (entity_index: u32, found: bool) {
	if doc == nil do return 0, false

	dir_len := math.sqrt(
		direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2],
	)
	if dir_len <= 1e-8 do return 0, false
	dir := [3]f32{direction[0] / dir_len, direction[1] / dir_len, direction[2] / dir_len}

	best := max_distance > 0 ? max_distance : f32(3.4e38)
	for &e in doc.entities {
		if !e.has_world || !e.has_render_model do continue
		centre := [3]f32{e.world[12], e.world[13], e.world[14]}
		scale := mth.mat4_column_scale(e.world)
		radius := max(max(abs(scale[0]), abs(scale[1])), abs(scale[2])) * 0.5
		if radius < 0.25 do radius = 0.25

		oc := [3]f32{origin[0] - centre[0], origin[1] - centre[1], origin[2] - centre[2]}
		b := oc[0] * dir[0] + oc[1] * dir[1] + oc[2] * dir[2]
		c := oc[0] * oc[0] + oc[1] * oc[1] + oc[2] * oc[2] - radius * radius
		disc := b * b - c
		if disc < 0 do continue
		t := -b - math.sqrt(disc)
		if t < 0 do t = -b + math.sqrt(disc)
		if t < 0 || t > best do continue
		best = t
		entity_index = e.entity_index
		found = true
	}
	return
}

map_db_mutation_remove :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> Map_DB_Service_Result {
	return mutation_remove_impl(doc, entity_index, dirty, nil, {})
}

// map_db_mutation_detach removes the subtree and returns its records. The caller
// owns the slice (allocated with `allocator`) and frees it after restore.
map_db_mutation_detach :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	allocator: runtime.Allocator,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> (result: Map_DB_Service_Result, records: []Detached_Record) {
	if allocator.procedure == nil do return err_result(.Invalid_Argument, "no allocator"), nil
	res := mutation_remove_impl(doc, entity_index, dirty, &records, allocator)
	return res, records
}

@(private)
mutation_remove_impl :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	dirty: ^map[ECS.Chunk_ID]bool,
	capture: ^[]Detached_Record,
	allocator: runtime.Allocator,
) -> Map_DB_Service_Result {
	if doc == nil do return err_result(.Invalid_Argument, "nil document")

	root_slot := map_db_find_entity(doc, entity_index)
	if root_slot < 0 do return err_result(.Not_Found, "entity not found")

	// Temporary bookkeeping uses the heap, not the document arena: a growing
	// arena does not reclaim these per-edit allocations.
	removed := make(map[int]bool)
	defer delete(removed)
	stack := make([dynamic]int, 0, 16)
	defer delete(stack)
	append(&stack, root_slot)
	for len(stack) > 0 {
		s := pop(&stack)
		if removed[s] do continue
		removed[s] = true
		for child in doc.entities[s].children {
			append(&stack, child)
		}
	}

	// Snapshot removed records while the document still holds them. Parent links
	// are stored as entity indices because slots shift.
	if capture != nil {
		records := make([]Detached_Record, len(removed), allocator)
		k := 0
		for e, slot in doc.entities {
			if !removed[slot] do continue
			rec := Detached_Record{entity = e}
			if e.parent >= 0 && e.parent < len(doc.entities) {
				rec.has_parent    = true
				rec.parent_entity = doc.entities[e.parent].entity_index
			}
			records[k] = rec
			k += 1
		}
		capture^ = records
	}

	// Surviving entities keep their relative order, so the k-th survivor lands
	// at slot k after the removals.
	survivor_count := len(doc.entities) - len(removed)
	survivor_parent := make([]u32, survivor_count)
	survivor_has_parent := make([]bool, survivor_count)
	defer {
		delete(survivor_parent)
		delete(survivor_has_parent)
	}

	k := 0
	for e, slot in doc.entities {
		if removed[slot] do continue
		if e.parent >= 0 && e.parent < len(doc.entities) {
			survivor_parent[k]     = doc.entities[e.parent].entity_index
			survivor_has_parent[k] = true
		}
		k += 1
	}

	// Drop chunk membership for the subtree, then remove chunks left empty.
	for &e, slot in doc.entities {
		if !removed[slot] do continue
		if e.has_chunk {
			mutation_remove_from_chunk(doc, e.chunk, e.entity_index, dirty)
			mutation_mark_dirty(dirty, e.chunk)
			e.chunk = ECS.CHUNK_INVALID
			e.has_chunk = false
		}
	}
	mutation_remove_empty_chunks(doc, dirty)

	// Remove entity slots highest first so lower slots stay stable.
	for slot := len(doc.entities) - 1; slot >= 0; slot -= 1 {
		if !removed[slot] do continue
		e := &doc.entities[slot]
		if capture == nil {
			delete(e.render_model.materials)
			delete(e.children)
			delete(e.asset_refs)
			delete(e.tags)
		}
		delete_key(&doc.entity_by_index, e.entity_index)
		append(&doc.free_entity_indices, e.entity_index)
		ordered_remove(&doc.entities, slot)
	}

	// Rebuild the index + hierarchy from the surviving records.
	clear(&doc.entity_by_index)
	for e, i in doc.entities {
		doc.entity_by_index[e.entity_index] = i
	}
	for &e in doc.entities {
		clear(&e.children)
		e.parent = -1
	}
	for i in 0 ..< survivor_count {
		if !survivor_has_parent[i] do continue
		parent_slot := map_db_find_entity(doc, survivor_parent[i])
		if parent_slot < 0 do continue
		doc.entities[i].parent = parent_slot
		mutation_bind_allocator(&doc.entities[parent_slot].children, doc.allocator)
		append(&doc.entities[parent_slot].children, i)
	}

	return ok_result()
}

// map_db_mutation_restore reinserts a detached subtree with its original
// entity indices and parent links. The caller frees `records` afterwards.
map_db_mutation_restore :: proc(
	doc: ^Map_DB_Document,
	records: []Detached_Record,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> Map_DB_Service_Result {
	if doc == nil do return err_result(.Invalid_Argument, "nil document")
	if len(records) == 0 do return ok_result()

	restored := make(map[u32]bool, len(records))
	defer delete(restored)
	for rec in records {
		if _, exists := doc.entity_by_index[rec.entity.entity_index]; exists {
			return err_result(.Invalid_Argument, "restored entity index is already in use")
		}
		restored[rec.entity.entity_index] = true
	}

	for rec in records {
		e := rec.entity
		e.parent     = -1
		e.chunk      = ECS.CHUNK_INVALID
		e.has_chunk  = false
		clear(&e.children)
		mutation_bind_allocator(&e.children, doc.allocator)

		slot := len(doc.entities)
		append(&doc.entities, e)
		doc.entity_by_index[e.entity_index] = slot

		mutation_release_free_index(doc, e.entity_index)
	}

	for rec in records {
		if !rec.has_parent do continue
		slot := map_db_find_entity(doc, rec.entity.entity_index)
		parent_slot := map_db_find_entity(doc, rec.parent_entity)
		if slot < 0 || parent_slot < 0 do continue
		doc.entities[slot].parent = parent_slot
		mutation_bind_allocator(&doc.entities[parent_slot].children, doc.allocator)
		append(&doc.entities[parent_slot].children, slot)
	}

	for rec in records {
		if rec.has_parent && restored[rec.parent_entity] do continue
		slot := map_db_find_entity(doc, rec.entity.entity_index)
		mutation_recompute_world_subtree(doc, slot, dirty)
	}

	return ok_result()
}

map_db_mutation_set_transform :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	transform: Core.Map_DB_Transform,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> Map_DB_Service_Result {
	if doc == nil do return err_result(.Invalid_Argument, "nil document")
	slot := map_db_find_entity(doc, entity_index)
	if slot < 0 do return err_result(.Not_Found, "entity not found")

	doc.entities[slot].transform.position = transform.position
	doc.entities[slot].transform.rotation = transform.rotation
	doc.entities[slot].transform.scale    = transform.scale
	doc.entities[slot].has_transform      = true

	mutation_recompute_world_subtree(doc, slot, dirty)
	return ok_result()
}

map_db_mutation_set_name :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	name: string,
) -> Map_DB_Service_Result {
	if doc == nil do return err_result(.Invalid_Argument, "nil document")
	slot := map_db_find_entity(doc, entity_index)
	if slot < 0 do return err_result(.Not_Found, "entity not found")

	doc.entities[slot].name = len(name) == 0 ? "" : strings_clone_to(name, doc.allocator)
	return ok_result()
}

map_db_mutation_set_parent :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	parent: u32,
	has_parent: bool,
	dirty: ^map[ECS.Chunk_ID]bool = nil,
) -> Map_DB_Service_Result {
	if doc == nil do return err_result(.Invalid_Argument, "nil document")
	slot := map_db_find_entity(doc, entity_index)
	if slot < 0 do return err_result(.Not_Found, "entity not found")

	parent_slot := -1
	if has_parent {
		parent_slot = map_db_find_entity(doc, parent)
		if parent_slot < 0 do return err_result(.Not_Found, "parent entity not found")
		if parent_slot == slot do return err_result(.Invalid_Argument, "cannot parent an entity to itself")

		// Reject cycles: the new parent must not be inside the subtree.
		cur := parent_slot
		for cur >= 0 {
			if cur == slot do return err_result(.Invalid_Argument, "reparent would create a cycle")
			cur = doc.entities[cur].parent
		}
	}

	e := &doc.entities[slot]
	if e.parent >= 0 {
		mutation_remove_child_slot(doc, e.parent, slot)
	}
	e.parent = parent_slot
	if parent_slot >= 0 {
		mutation_bind_allocator(&doc.entities[parent_slot].children, doc.allocator)
		append(&doc.entities[parent_slot].children, slot)
	}

	mutation_recompute_world_subtree(doc, slot, dirty)
	return ok_result()
}

map_db_mutation_find :: proc(doc: ^Map_DB_Document, name: string) -> (entity_index: u32, found: bool) {
	if doc == nil || len(name) == 0 do return 0, false
	for e in doc.entities {
		if e.name == name do return e.entity_index, true
	}
	return 0, false
}

@(private)
mutation_parent_slot :: proc(
	doc: ^Map_DB_Document,
	desc: Core.Map_DB_Entity_Desc,
) -> (int, Map_DB_Service_Result) {
	if !desc.has_parent do return -1, {}
	slot := map_db_find_entity(doc, desc.parent)
	if slot < 0 do return -1, err_result(.Not_Found, "parent entity not found")
	return slot, {}
}

// Nested arrays start zero-valued, so their first append would capture the
// ambient context allocator rather than the document's. Bind it explicitly.
@(private)
mutation_bind_allocator :: proc(arr: ^$T/[dynamic]$E, allocator: runtime.Allocator) {
	if arr.allocator.procedure == nil do arr.allocator = allocator
}

@(private)
remove_all_value :: proc(arr: ^[dynamic]$E, value: E) {
	for i := 0; i < len(arr); {
		if arr[i] == value {
			ordered_remove(arr, i)
			continue
		}
		i += 1
	}
}

@(private)
mutation_release_free_index :: proc(doc: ^Map_DB_Document, index: u32) {
	remove_all_value(&doc.free_entity_indices, index)
	if index >= doc.next_entity_index do doc.next_entity_index = index + 1
}

@(private)
mutation_mark_dirty :: proc(dirty: ^map[ECS.Chunk_ID]bool, id: ECS.Chunk_ID) {
	if dirty == nil || id == ECS.CHUNK_INVALID do return
	if dirty^ == nil do dirty^ = make(map[ECS.Chunk_ID]bool)
	dirty^[id] = true
}

@(private)
mutation_allocate_entity_index :: proc(doc: ^Map_DB_Document) -> u32 {
	for len(doc.free_entity_indices) > 0 {
		idx := pop(&doc.free_entity_indices)
		if _, exists := doc.entity_by_index[idx]; !exists {
			return idx
		}
	}
	for {
		idx := doc.next_entity_index
		doc.next_entity_index += 1
		if _, exists := doc.entity_by_index[idx]; !exists {
			return idx
		}
	}
}

// Recompute the world matrix (and chunk membership) for `slot` and every
// descendant. `children` holds slot indices, and this proc never appends or
// removes entities, so the recursion is stable.
@(private)
mutation_recompute_world_subtree :: proc(
	doc: ^Map_DB_Document,
	slot: int,
	dirty: ^map[ECS.Chunk_ID]bool,
) {
	if slot < 0 || slot >= len(doc.entities) do return

	parent_world := mth.MAT4_IDENTITY
	parent_slot := doc.entities[slot].parent
	if parent_slot >= 0 && parent_slot < len(doc.entities) && doc.entities[parent_slot].has_world {
		parent_world = doc.entities[parent_slot].world
	}

	local := mth.mat4_from_trs(
		doc.entities[slot].transform.position,
		doc.entities[slot].transform.rotation,
		doc.entities[slot].transform.scale,
	)
	doc.entities[slot].world     = mth.mat4_mul(parent_world, local)
	doc.entities[slot].has_world = true

	mutation_assign_chunk(doc, slot, dirty)
	// A world change invalidates the chunk's runtime entities even when the
	// entity stays inside the same chunk: the streamer only rebuilds dirty
	// chunks, so without this a same-chunk move never reaches the renderer.
	if doc.entities[slot].has_chunk {
		mutation_mark_dirty(dirty, doc.entities[slot].chunk)
	}

	for child in doc.entities[slot].children {
		mutation_recompute_world_subtree(doc, child, dirty)
	}
}

@(private)
mutation_assign_chunk :: proc(
	doc: ^Map_DB_Document,
	slot: int,
	dirty: ^map[ECS.Chunk_ID]bool,
) {
	e := &doc.entities[slot]
	chunk_size := doc.metadata.chunk_size
	if chunk_size <= 0 do return

	world_pos := mth.Vec3{e.world[12], e.world[13], e.world[14]}
	new_id := ECS.chunk_calculate_from_position(world_pos, chunk_size)
	if new_id == ECS.CHUNK_INVALID do return
	if e.has_chunk && e.chunk == new_id do return

	if e.has_chunk {
		mutation_remove_from_chunk(doc, e.chunk, e.entity_index, dirty)
		mutation_mark_dirty(dirty, e.chunk)
	}

	e.chunk     = new_id
	e.has_chunk = true
	mutation_add_to_chunk(doc, new_id, e.entity_index, dirty)
	mutation_mark_dirty(dirty, new_id)
}

@(private)
mutation_add_to_chunk :: proc(
	doc: ^Map_DB_Document,
	chunk_id: ECS.Chunk_ID,
	entity_index: u32,
	dirty: ^map[ECS.Chunk_ID]bool,
) {
	ci := map_db_find_chunk(doc, chunk_id)
	if ci < 0 {
		name_buf: [32]u8
		name_str := fmt.bprintf(name_buf[:], "chunk_%016X", u64(chunk_id))
		c := Map_Chunk {
			id       = chunk_id,
			name     = strings_clone_to(name_str, doc.allocator),
			bounds   = ECS.chunk_calculate_bounds(chunk_id, doc.metadata.chunk_size),
			flags    = {.Persistent, .Streamable},
			entities = make([dynamic]u32, 0, 8, doc.allocator),
		}
		append(&doc.chunks, c)
		ci = len(doc.chunks) - 1
		if doc.chunk_by_id == nil {
			doc.chunk_by_id = make(map[ECS.Chunk_ID]int, doc.allocator)
		}
		doc.chunk_by_id[chunk_id] = ci
	}

	for existing in doc.chunks[ci].entities {
		if existing == entity_index do return
	}
	mutation_bind_allocator(&doc.chunks[ci].entities, doc.allocator)
	append(&doc.chunks[ci].entities, entity_index)
	mutation_mark_dirty(dirty, chunk_id)
}

@(private)
mutation_remove_from_chunk :: proc(
	doc: ^Map_DB_Document,
	chunk_id: ECS.Chunk_ID,
	entity_index: u32,
	dirty: ^map[ECS.Chunk_ID]bool,
) {
	ci := map_db_find_chunk(doc, chunk_id)
	if ci < 0 do return

	ents := &doc.chunks[ci].entities
	remove_all_value(ents, entity_index)
	mutation_mark_dirty(dirty, chunk_id)
}

@(private)
mutation_remove_empty_chunks :: proc(
	doc: ^Map_DB_Document,
	dirty: ^map[ECS.Chunk_ID]bool,
) {
	for i := len(doc.chunks) - 1; i >= 0; i -= 1 {
		if len(doc.chunks[i].entities) != 0 do continue
		id := doc.chunks[i].id
		delete(doc.chunks[i].entities)
		ordered_remove(&doc.chunks, i)
		mutation_mark_dirty(dirty, id)
	}
	// ordered_remove shifts every later slot; rebuild the id index.
	map_db_rebuild_chunk_index(doc)
}

@(private)
mutation_remove_child_slot :: proc(doc: ^Map_DB_Document, parent_slot, child_slot: int) {
	if parent_slot < 0 || parent_slot >= len(doc.entities) do return
	remove_all_value(&doc.entities[parent_slot].children, child_slot)
}
