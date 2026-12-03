// BF_MapDB/tests_stream_sync.odin
//
// Regression coverage for moving a parent whose children live in a different
// chunk. Editing the parent used to rebuild every affected chunk by unstreaming
// and restreaming it; when a child chunk was rebuilt before its parent chunk the
// child re-parented to an entity that was then destroyed, so whole subtrees
// collapsed to their local matrix (models disappeared) and the object no longer
// tracked the gizmo. The streamer now reconciles loaded chunks in place, so a
// drag keeps the exact same runtime entities and their world matrices match the
// document.

package BF_MapDB

import "core:fmt"
import "core:testing"
import "core:mem/virtual"
import Core "../../Core"
import mth "../../Core/BF_Math"
import ECS "../BF_ECS"

@(private = "file")
sync_expect_near :: proc(t: ^testing.T, got, want: f32, label: string) {
	testing.expectf(t, abs(got - want) < 1e-4, "%s: got %v, want %v", label, got, want)
}

@(private = "file")
sync_add :: proc(
	doc: ^Map_DB_Document,
	name: string,
	parent: u32,
	has_parent: bool,
	pos: mth.Vec3,
	rotation: quaternion128,
) -> u32 {
	res, index := map_db_mutation_add(doc, Core.Map_DB_Entity_Desc {
		name          = name,
		parent        = parent,
		has_parent    = has_parent,
		has_transform = true,
		transform     = {position = pos, rotation = rotation, scale = {1, 1, 1}},
	})
	assert(res.error == .None)
	return index
}

@(test)
stream_sync_preserves_children_through_a_parent_move :: proc(t: ^testing.T) {
	CHUNK := f32(4)

	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		testing.fail(t)
		return
	}
	defer virtual.arena_destroy(&arena)
	alloc := virtual.arena_allocator(&arena)

	settings := ECS.WORLD_DEFAULT_SETTINGS
	settings.entities_capacity = 4096
	settings.builtin_capacity = 4096
	chunk_settings := ECS.CHUNK_INDEX_DEFAULT_SETTINGS
	chunk_settings.chunk_size = CHUNK
	chunk_settings.initial_capacity = 64
	settings.chunk_index = &chunk_settings

	world := ECS.world_create(settings)
	if world == nil {
		testing.fail(t)
		return
	}
	defer ECS.world_destroy(world)

	doc: Map_DB_Document
	map_db_init(&doc, alloc)
	defer map_db_destroy(&doc)
	doc.metadata.chunk_size = CHUNK

	halfturn: quaternion128 = quaternion(w = 0, x = 0, y = 1, z = 0)
	identity: quaternion128 = quaternion(w = 1, x = 0, y = 0, z = 0)

	root := sync_add(&doc, "root", 0, false, {0, 0, 0}, halfturn)
	child_a := sync_add(&doc, "child_a", root, true, {1.5, 0, 0}, identity)
	child_b := sync_add(&doc, "child_b", root, true, {2.5, 0.5, 0}, identity)

	root_slot := map_db_find_entity(&doc, root)
	child_a_slot := map_db_find_entity(&doc, child_a)

	// The 180° Y rotation flips the children to -X, so they sit in a different
	// chunk than the root. That split is what made the old restream order matter.
	testing.expectf(
		t,
		doc.entities[child_a_slot].chunk != doc.entities[root_slot].chunk,
		"test setup expects children in a different chunk than the root",
	)

	streamer: Map_DB_Streamer
	ok := map_db_streamer_init(&streamer, world, &doc, {chunk_size = CHUNK, auto_activate = true})
	testing.expect(t, ok)
	if !ok do return
	defer map_db_streamer_destroy(&streamer)

	res := map_db_streamer_stream_all(&streamer)
	testing.expect_value(t, res.error, Stream_Error.None)

	bindings: streamer_bindings
	testing.expect(t, streamer_resolve_bindings(&bindings, world))

	before_root := map_db_streamer_lookup(&streamer, root)
	before_a := map_db_streamer_lookup(&streamer, child_a)
	before_b := map_db_streamer_lookup(&streamer, child_b)
	testing.expect(t, before_root != ECS.ENTITY_INVALID)
	testing.expect(t, before_a != ECS.ENTITY_INVALID)
	testing.expect(t, before_b != ECS.ENTITY_INVALID)

	// Drag the root along +X. The children ride along and every affected chunk
	// is marked dirty.
	dirty := make(map[ECS.Chunk_ID]bool)
	defer delete(dirty)
	move := Core.Map_DB_Transform {
		position = {0.5, 0, 0},
		rotation = halfturn,
		scale    = {1, 1, 1},
	}
	expect_res := map_db_mutation_set_transform(&doc, root, move, &dirty)
	testing.expect_value(t, expect_res.error, Map_DB_Service_Error.None)
	testing.expect(t, len(dirty) > 0)

	// Replay the lifecycle step: reconcile each loaded dirty chunk in place, then
	// repair parent links.
	ids := make([dynamic]ECS.Chunk_ID, 0, len(dirty), context.temp_allocator)
	defer delete(ids)
	for id, _ in dirty do append(&ids, id)
	for id in ids {
		if map_db_streamer_chunk_state(&streamer, id) != .Loaded do continue
		testing.expect(t, map_db_streamer_sync_chunk(&streamer, id))
	}
	for id in ids do map_db_streamer_relink_chunk(&streamer, id)

	// No churn: the runtime handles must be the originals.
	testing.expect_value(t, map_db_streamer_lookup(&streamer, root), before_root)
	testing.expect_value(t, map_db_streamer_lookup(&streamer, child_a), before_a)
	testing.expect_value(t, map_db_streamer_lookup(&streamer, child_b), before_b)

	targets := [3]struct {
		index: u32,
		label: string,
	}{{root, "root"}, {child_a, "child_a"}, {child_b, "child_b"}}
	for target in targets {
		runtime := map_db_streamer_lookup(&streamer, target.index)
		if runtime == ECS.ENTITY_INVALID {
			testing.expectf(t, false, "%s has no runtime entity", target.label)
			continue
		}
		slot := map_db_find_entity(&doc, target.index)
		doc_world := doc.entities[slot].world

		raw := bindings.transform.get(bindings.transform.table, runtime)
		if raw == nil {
			testing.expectf(t, false, "%s has no runtime transform", target.label)
			continue
		}
		tr := cast(^ECS.Transform)raw
		sync_expect_near(t, tr.world[12], doc_world[12], fmt.tprintf("%s world x", target.label))
		sync_expect_near(t, tr.world[13], doc_world[13], fmt.tprintf("%s world y", target.label))
		sync_expect_near(t, tr.world[14], doc_world[14], fmt.tprintf("%s world z", target.label))

		// The parent link must resolve to the live runtime parent, never to a
		// destroyed entity.
		parent_slot := doc.entities[slot].parent
		if parent_slot < 0 do continue
		parent_index := doc.entities[parent_slot].entity_index
		expected_parent := map_db_streamer_lookup(&streamer, parent_index)
		if expected_parent == ECS.ENTITY_INVALID {
			testing.expectf(t, false, "%s parent has no runtime entity", target.label)
			continue
		}
		parent_raw := bindings.parent.get(bindings.parent.table, runtime)
		if parent_raw == nil {
			testing.expectf(t, false, "%s lost its parent component", target.label)
			continue
		}
		parent_component := cast(^ECS.Parent)parent_raw
		testing.expect_value(t, parent_component.entity, expected_parent)
	}
}
