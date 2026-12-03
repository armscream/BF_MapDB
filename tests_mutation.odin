// Engine/src/Modules/BF_MapDB/tests_mutation.odin
//
// DP1: document mutation. These tests call the package-level helpers directly
// (no service / ECS world), so they run in a plain `odin test` of BF_MapDB.
package BF_MapDB

import "core:testing"
import "core:mem/virtual"
import mth "../../Core/BF_Math"
import Core "../../Core"
import ECS "../BF_ECS"

@(private = "file")
expect_near :: proc(t: ^testing.T, got, want: f32) {
	testing.expectf(t, abs(got - want) < 1e-4, "got %v, want %v", got, want)
}

@(private = "file")
add_node :: proc(
	t: ^testing.T,
	doc: ^Map_DB_Document,
	name: string,
	parent := u32(0),
	has_parent := false,
	pos := mth.Vec3{0, 0, 0},
) -> (u32, Map_DB_Service_Result) {
	res, index := map_db_mutation_add(doc, Core.Map_DB_Entity_Desc {
		name          = name,
		parent        = parent,
		has_parent    = has_parent,
		has_transform = true,
		transform     = {
			position = pos,
			rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
			scale    = {1, 1, 1},
		},
	})
	return index, res
}

@(test)
mutation_add_transform_reparent_remove_and_save_round_trip :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&arena)

	alloc := virtual.arena_allocator(&arena)
	doc := Map_DB_Document{allocator = alloc}
	map_db_init(&doc, alloc)
	defer map_db_destroy(&doc)
	doc.metadata.chunk_size = 64

	root, root_res := add_node(t, &doc, "root", pos = {1, 0, 1})
	testing.expect_value(t, root_res.error, Map_DB_Service_Error.None)

	child, child_res := add_node(t, &doc, "child", root, true, {3, 0, 3})
	testing.expect_value(t, child_res.error, Map_DB_Service_Error.None)

	far, far_res := add_node(t, &doc, "far", pos = {100, 0, 100})
	testing.expect_value(t, far_res.error, Map_DB_Service_Error.None)

	testing.expect_value(t, len(doc.entities), 3)
	testing.expect_value(t, len(doc.entity_by_index), 3)

	found_index, found := map_db_mutation_find(&doc, "child")
	testing.expect(t, found)
	testing.expect_value(t, found_index, child)
	_, missing := map_db_mutation_find(&doc, "no_such_entity")
	testing.expect(t, !missing)

	root_slot := map_db_find_entity(&doc, root)
	child_slot := map_db_find_entity(&doc, child)
	far_slot := map_db_find_entity(&doc, far)
	testing.expect(t, root_slot >= 0 && child_slot >= 0 && far_slot >= 0)
	testing.expect_value(t, doc.entities[child_slot].parent, root_slot)

	// World = parent world * local; root at (1,0,1) + child local (3,0,3).
	expect_near(t, doc.entities[child_slot].world[12], 4)
	expect_near(t, doc.entities[child_slot].world[14], 4)

	root_chunk := ECS.chunk_calculate_from_position({1, 0, 1}, 64)
	child_chunk := ECS.chunk_calculate_from_position({4, 0, 4}, 64)
	testing.expect_value(t, doc.entities[child_slot].chunk, child_chunk)
	root_chunk_slot := map_db_find_chunk(&doc, root_chunk)
	testing.expect(t, root_chunk_slot >= 0)

	// Move the child into a different chunk; membership must follow.
	move := Core.Map_DB_Transform {
		position = {70, 0, 70},
		rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
		scale    = {1, 1, 1},
	}
	move_res := map_db_mutation_set_transform(&doc, child, move)
	testing.expect_value(t, move_res.error, Map_DB_Service_Error.None)

	moved_chunk := ECS.chunk_calculate_from_position({70, 0, 70}, 64)
	testing.expect_value(t, doc.entities[child_slot].chunk, moved_chunk)
	testing.expect(t, moved_chunk != child_chunk)
	old_chunk_slot := map_db_find_chunk(&doc, child_chunk)
	if old_chunk_slot >= 0 {
		for ei in doc.chunks[old_chunk_slot].entities {
			testing.expect(t, ei != child)
		}
	}
	moved_chunk_slot := map_db_find_chunk(&doc, moved_chunk)
	testing.expect(t, moved_chunk_slot >= 0)
	found_child := false
	for ei in doc.chunks[moved_chunk_slot].entities {
		if ei == child do found_child = true
	}
	testing.expect(t, found_child)

	// Reparent: the old parent drops the child, the new one gains it.
	parent_res := map_db_mutation_set_parent(&doc, child, far, true)
	testing.expect_value(t, parent_res.error, Map_DB_Service_Error.None)

	child_slot = map_db_find_entity(&doc, child)
	root_slot = map_db_find_entity(&doc, root)
	far_slot = map_db_find_entity(&doc, far)
	testing.expect_value(t, doc.entities[child_slot].parent, far_slot)
	for ci in doc.entities[root_slot].children {
		testing.expect(t, ci != child_slot)
	}
	on_far := false
	for ci in doc.entities[far_slot].children {
		if ci == child_slot do on_far = true
	}
	testing.expect(t, on_far)

	// A cycle (parenting the ancestor under its own descendant) must fail.
	cycle := map_db_mutation_set_parent(&doc, far, child, true)
	testing.expect_value(t, cycle.error, Map_DB_Service_Error.Invalid_Argument)
	self := map_db_mutation_set_parent(&doc, child, child, true)
	testing.expect_value(t, self.error, Map_DB_Service_Error.Invalid_Argument)

	// Save / reload keeps counts, names, hierarchy, transforms and chunks.
	buf, save_res := bmap_save_to_bytes(&doc)
	testing.expect_value(t, save_res.error, BMAP_Error.None)
	defer delete(buf)
	if save_res.error != .None do return

	loaded_arena: virtual.Arena
	if err := virtual.arena_init_growing(&loaded_arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&loaded_arena)

	loaded_alloc := virtual.arena_allocator(&loaded_arena)
	loaded := Map_DB_Document{allocator = loaded_alloc}
	map_db_init(&loaded, loaded_alloc)
	defer map_db_destroy(&loaded)
	load_res := bmap_load_from_bytes(&loaded, buf)
	testing.expect_value(t, load_res.error, BMAP_Error.None)
	if load_res.error != .None do return

	testing.expect_value(t, len(loaded.entities), len(doc.entities))
	for e in doc.entities {
		slot := map_db_find_entity(&loaded, e.entity_index)
		testing.expect(t, slot >= 0)
		if slot < 0 do continue
		e2 := loaded.entities[slot]
		testing.expect_value(t, e2.name, e.name)
		testing.expect_value(t, e2.parent, e.parent)
		expect_near(t, e2.transform.position.x, e.transform.position.x)
		expect_near(t, e2.world[12], e.world[12])
		testing.expect_value(t, e2.has_chunk, e.has_chunk)
		if e.has_chunk do testing.expect_value(t, e2.chunk, e.chunk)
	}

	// Remove the root (now childless), then the far subtree.
	remove_root := map_db_mutation_remove(&doc, root)
	testing.expect_value(t, remove_root.error, Map_DB_Service_Error.None)
	testing.expect_value(t, map_db_find_entity(&doc, root), -1)

	remove_far := map_db_mutation_remove(&doc, far)
	testing.expect_value(t, remove_far.error, Map_DB_Service_Error.None)
	testing.expect_value(t, len(doc.entities), 0)
	testing.expect_value(t, len(doc.entity_by_index), 0)
	testing.expect_value(t, len(doc.chunks), 0)
	testing.expect_value(t, len(doc.free_entity_indices), 3)
}

@(test)
mutation_captured_subtree_restores_identity_and_hierarchy :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&arena)

	alloc := virtual.arena_allocator(&arena)
	doc := Map_DB_Document{allocator = alloc}
	map_db_init(&doc, alloc)
	defer map_db_destroy(&doc)
	doc.metadata.chunk_size = 64

	root, _ := add_node(t, &doc, "root", pos = {1, 0, 1})
	child, _ := add_node(t, &doc, "child", root, true, {3, 0, 3})
	grand, _ := add_node(t, &doc, "grand", child, true, {0, 2, 0})
	sibling, _ := add_node(t, &doc, "sibling", root, true, {-1, 0, 0})

	res, records := map_db_mutation_detach(&doc, child, alloc)
	testing.expect_value(t, res.error, Map_DB_Service_Error.None)
	testing.expect(t, len(records) == 2)
	testing.expect_value(t, map_db_find_entity(&doc, child), -1)
	testing.expect_value(t, map_db_find_entity(&doc, grand), -1)
	testing.expect(t, map_db_find_entity(&doc, root) >= 0)
	testing.expect(t, map_db_find_entity(&doc, sibling) >= 0)
	testing.expect_value(t, len(doc.entities), 2)

	// get_entity reads the fields undo records need.
	info: Core.Map_DB_Entity_Info
	get_res := map_db_mutation_get(&doc, sibling, &info)
	testing.expect_value(t, get_res.error, Map_DB_Service_Error.None)
	testing.expect_value(t, info.entity_index, sibling)
	testing.expect_value(t, string(info.name[:info.name_length]), "sibling")
	testing.expect_value(t, info.parent, root)
	testing.expect(t, info.has_parent)

	restore_res := map_db_mutation_restore(&doc, records)
	testing.expect_value(t, restore_res.error, Map_DB_Service_Error.None)
	delete(records, alloc)

	// Identity, hierarchy and world matrices survive the round-trip.
	child_slot := map_db_find_entity(&doc, child)
	grand_slot := map_db_find_entity(&doc, grand)
	root_slot := map_db_find_entity(&doc, root)
	testing.expect(t, child_slot >= 0 && grand_slot >= 0 && root_slot >= 0)
	testing.expect_value(t, doc.entities[child_slot].parent, root_slot)
	testing.expect_value(t, doc.entities[grand_slot].parent, child_slot)
	testing.expect_value(t, doc.entities[child_slot].name, "child")
	expect_near(t, doc.entities[child_slot].world[12], 4)
	expect_near(t, doc.entities[grand_slot].world[13], 2)

	// Chunk membership is rebuilt, and the restored indices left the free list.
	testing.expect(t, doc.entities[grand_slot].has_chunk)
	for idx in doc.free_entity_indices {
		testing.expect(t, idx != child && idx != grand)
	}

	// add_at recreates an entity with a caller-chosen index.
	remove_sibling := map_db_mutation_remove(&doc, sibling)
	testing.expect_value(t, remove_sibling.error, Map_DB_Service_Error.None)
	desc := Core.Map_DB_Entity_Desc {
		name          = "sibling2",
		parent        = root,
		has_parent    = true,
		has_transform = true,
		transform     = {position = {-1, 0, 0}, rotation = quaternion(w = 1, x = 0, y = 0, z = 0), scale = {1, 1, 1}},
	}
	at_res := map_db_mutation_add_at(&doc, sibling, desc)
	testing.expect_value(t, at_res.error, Map_DB_Service_Error.None)
	sibling_slot := map_db_find_entity(&doc, sibling)
	testing.expect(t, sibling_slot >= 0)
	if sibling_slot >= 0 do testing.expect_value(t, doc.entities[sibling_slot].name, "sibling2")
}

@(test)
mutation_cycles_keep_the_arena_at_its_high_water_mark :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&arena)

	alloc := virtual.arena_allocator(&arena)
	doc := Map_DB_Document{allocator = alloc}
	map_db_init(&doc, alloc)
	defer map_db_destroy(&doc)
	doc.metadata.chunk_size = 64

	root, root_res := add_node(t, &doc, "root")
	testing.expect_value(t, root_res.error, Map_DB_Service_Error.None)
	child, child_res := add_node(t, &doc, "child", root, true)
	testing.expect_value(t, child_res.error, Map_DB_Service_Error.None)

	// One warm-up cycle stabilises the dynamic-array / map capacities.
	// The cycling child deliberately has no name: names are arena-owned for
	// the document's lifetime, so renaming on every edit would grow the
	// arena by design.
	_ = map_db_mutation_remove(&doc, child)
	child_again, again_res := add_node(t, &doc, "", root, true)
	testing.expect_value(t, again_res.error, Map_DB_Service_Error.None)
	testing.expect_value(t, child_again, child) // freed index is reused

	baseline := arena.total_used
	for _ in 0 ..< 10_000 {
		res := map_db_mutation_remove(&doc, child_again)
		testing.expect_value(t, res.error, Map_DB_Service_Error.None)
		next_child, add_res := add_node(t, &doc, "", root, true)
		testing.expect_value(t, add_res.error, Map_DB_Service_Error.None)
		child_again = next_child
	}

	testing.expect_value(t, len(doc.entities), 2)
	testing.expect_value(t, len(doc.entity_by_index), 2)
	testing.expect_value(t, len(doc.chunks), 1)
	testing.expect_value(t, child_again, child)
	testing.expectf(
		t,
		arena.total_used <= baseline + 8 * 1024,
		"arena grew from %d to %d bytes over 10k edit cycles",
		baseline,
		arena.total_used,
	)
}

// DP6: the Folder Tree reads the hierarchy through these two calls, so their
// order and their response to reparenting and removal are pinned here.
@(test)
mutation_hierarchy_reads_track_parenting_and_removal :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&arena)

	alloc := virtual.arena_allocator(&arena)
	doc := Map_DB_Document{allocator = alloc}
	map_db_init(&doc, alloc)
	defer map_db_destroy(&doc)
	doc.metadata.chunk_size = 64

	a, _ := add_node(t, &doc, "a")
	b, _ := add_node(t, &doc, "b")
	c, _ := add_node(t, &doc, "c", a, true)
	d, _ := add_node(t, &doc, "d", a, true)

	buf: [8]u32
	testing.expect_value(t, map_db_mutation_roots(&doc, nil, 0), 2)
	testing.expect_value(t, map_db_mutation_roots(&doc, raw_data(buf[:]), 8), 2)
	testing.expect_value(t, buf[0], a)
	testing.expect_value(t, buf[1], b)

	// Children keep document order, and a leaf reports none.
	testing.expect_value(t, map_db_mutation_children(&doc, a, raw_data(buf[:]), 8), 2)
	testing.expect_value(t, buf[0], c)
	testing.expect_value(t, buf[1], d)
	testing.expect_value(t, map_db_mutation_children(&doc, c, nil, 0), 0)

	// Reparent c under b; the roots and both child lists follow.
	move := map_db_mutation_set_parent(&doc, c, b, true)
	testing.expect_value(t, move.error, Map_DB_Service_Error.None)
	testing.expect_value(t, map_db_mutation_children(&doc, a, raw_data(buf[:]), 8), 1)
	testing.expect_value(t, buf[0], d)
	testing.expect_value(t, map_db_mutation_children(&doc, b, raw_data(buf[:]), 8), 1)
	testing.expect_value(t, buf[0], c)

	// Removing b takes c with it, from the roots and from every child list.
	remove := map_db_mutation_remove(&doc, b)
	testing.expect_value(t, remove.error, Map_DB_Service_Error.None)
	testing.expect_value(t, map_db_mutation_roots(&doc, raw_data(buf[:]), 8), 1)
	testing.expect_value(t, buf[0], a)
	testing.expect_value(t, map_db_mutation_children(&doc, a, raw_data(buf[:]), 8), 1)
	testing.expect_value(t, buf[0], d)
	testing.expect_value(t, map_db_mutation_children(&doc, c, nil, 0), 0)

	// A truncated write reports the full count but fills only the capacity.
	testing.expect_value(t, map_db_mutation_children(&doc, a, raw_data(buf[:]), 0), 1)
	testing.expect_value(t, map_db_mutation_children(&doc, 9999, nil, 0), 0)
}

// DP7: placing a model from the Asset Browser goes through add_entity with a
// render model. The streamer resolves the model by source, so insertion must
// register the asset, and extraction hides any entity whose Spatial_State is
// not Visible.
@(test)
mutation_placement_registers_a_render_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&arena)

	alloc := virtual.arena_allocator(&arena)
	doc := Map_DB_Document{allocator = alloc}
	map_db_init(&doc, alloc)
	defer map_db_destroy(&doc)
	doc.metadata.chunk_size = 64

	res, placed := map_db_mutation_add(&doc, Core.Map_DB_Entity_Desc {
		name          = "box",
		has_transform = true,
		transform     = {
			position = {16, 0, 16},
			rotation = quaternion(w = 1, x = 0, y = 0, z = 0),
			scale    = {1, 1, 1},
		},
		render_model  = {source = "models/box.bmodel", has_model = true},
	})
	testing.expect_value(t, res.error, Map_DB_Service_Error.None)

	slot := map_db_find_entity(&doc, placed)
	testing.expect(t, slot >= 0)
	testing.expect(t, doc.entities[slot].has_render_model)
	testing.expect_value(t, doc.entities[slot].render_model.model_source, "models/box.bmodel")
	testing.expect(t, .Visible in doc.entities[slot].render_model.flags)
	testing.expect(t, .Visible in doc.entities[slot].spatial_state.flags)
	testing.expect(t, doc.entities[slot].has_chunk)

	testing.expect_value(t, len(doc.assets), 1)
	testing.expect_value(t, doc.assets[0].type, Core.Asset_Type.Model)
	testing.expect_value(t, doc.assets[0].source, "models/box.bmodel")

	info: Core.Map_DB_Entity_Info
	testing.expect_value(t, map_db_mutation_get(&doc, placed, &info).error, Map_DB_Service_Error.None)
	testing.expect(t, info.has_render_model)
	testing.expect_value(t, string(info.model[:info.model_length]), "models/box.bmodel")
}
