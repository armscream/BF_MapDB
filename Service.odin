// Engine/src/Modules/BF_MapDB/Service.odin
//
// Public service vtable + module-internal runtime state.
//
// Core SDK wrappers (Core.engine_load_bmap, ...) reach the module through the
// vtable; Map_DB_Service's layout is module-internal and Core only dereferences
// its procs by name. Non-trivial state lives in Map_DB_Runtime_State behind
// `service.instance`.
//
// module_register allocates the runtime + service and registers the service;
// module_activate registers the per-frame streaming DAG system; unload tears
// both down.
package BF_MapDB

import "core:fmt"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import Core "../../Core"
import ECS "../BF_ECS"

// Stable name the engine uses in Service_Registry.by_name.
MAPDB_SERVICE_NAME :: "BF_MapDB.Service"

// Opaque to the engine; only BF_MapDB dereferences the runtime behind it.
Map_DB_Handle :: distinct u32

MAP_DB_HANDLE_INVALID :: Map_DB_Handle(0)

Map_DB_Service_Error :: enum i32 {
	None,
	Invalid_Path,        // empty / non-existent file
	Bad_Format,          // GLTF or .bmap failed to parse
	World_Mismatch,      // world's chunk_index.chunk_size != project
	Already_Loaded,      // a map is already loaded; release first
	Not_Loaded,          // operation requires a loaded map
	IO_Error,            // disk read / write failure
	Not_Found            = 8, // entity / name not in the document
	Invalid_Argument     = 9, // cycle, self-parent, or malformed request
}

Map_DB_Service_Result :: struct {
	error:   Map_DB_Service_Error,
	message: string,
}

ok_result :: proc() -> Map_DB_Service_Result {
	return Map_DB_Service_Result{}
}

err_result :: proc(e: Map_DB_Service_Error, msg: string) -> Map_DB_Service_Result {
	return Map_DB_Service_Result{error = e, message = msg}
}

// The editor owns the undo stack; MapDB only holds the records behind the
// opaque token.
@(private)
Detached_Subtree :: struct {
	records: []Detached_Record,
}

// Owning runtime blob behind `service.instance`. New maps replace old ones; the
// document is destroyed and the arena reset on each release.
Map_DB_Runtime_State :: struct {
	allocator:    mem.Allocator,

	// Project chunk_size at the last successful load/bake; authoritative for
	// every operation against the loaded document (metadata.chunk_size is
	// ignored).
	project_chunk_size: f32,

	// Growing virtual arena: document arrays + strings live here and the whole
	// map is wiped in O(1) on release.
	doc_arena:    virtual.Arena,
	doc:          Map_DB_Document,

	// Heap-allocated so tests can also build one on the stack.
	streamer:     ^Map_DB_Streamer,

	// Loaded document / streamer are valid iff this is true.
	has_map:      bool,

	// Chunks whose document contents changed since the last .PreUpdate.
	dirty_chunks: map[ECS.Chunk_ID]bool,

	// Path of the last successful load / save. Owned by `allocator`, not the
	// doc arena, so it survives arena resets. Empty when no map is loaded.
	bmap_path:    string,

	// Detached subtrees held for undo, keyed by an editor-owned token.
	detached: map[u64]Detached_Subtree,
	next_detach_token: u64,

	// Generation counter; handle values come from this.
	handle_gen:   u32,
}

// The engine looks this up via service_find(SERVICE_REGISTRY, ...) and calls
// the procs below.
Map_DB_Service :: struct {
	// Module-private state; Core never dereferences it.
	instance:     rawptr,

	// Called by Service_Registry during module unload.
	destroy:      proc(instance: rawptr),

	bake_gltf_to_file:  proc(gltf_path: string, bmap_path: string, map_name: string) -> Map_DB_Service_Result,
	load_bmap:          proc(bmap_path: string, map_name: string) -> Map_DB_Handle,
	release:            proc() -> Map_DB_Service_Result,
	stream_all:         proc() -> Map_DB_Service_Result,
	project_chunk_size: proc() -> f32,
	has_map:            proc() -> bool,
	save_bmap:          proc(bmap_path: string) -> Map_DB_Service_Result,
	current_bmap_path:  proc() -> string,

	// Document mutation. Append-only so older vtable offsets stay valid.
	add_entity:            proc(desc: Core.Map_DB_Entity_Desc) -> (Map_DB_Service_Result, u32),
	remove_entity:         proc(entity_index: u32) -> Map_DB_Service_Result,
	set_entity_transform:  proc(entity_index: u32, transform: Core.Map_DB_Transform) -> Map_DB_Service_Result,
	set_entity_name:       proc(entity_index: u32, name: string) -> Map_DB_Service_Result,
	set_entity_parent:     proc(entity_index: u32, parent: u32, has_parent: bool) -> Map_DB_Service_Result,
	find_entity:           proc(name: string) -> (entity_index: u32, found: bool),

	// Replaces the loaded document with an empty untitled one. Appended to keep
	// older offsets valid.
	new_bmap:              proc() -> Map_DB_Service_Result,
	get_entity:             proc(entity_index: u32, out: ^Core.Map_DB_Entity_Info) -> Map_DB_Service_Result,
	add_entity_at:          proc(entity_index: u32, desc: Core.Map_DB_Entity_Desc) -> Map_DB_Service_Result,
	remove_entity_captured: proc(entity_index: u32) -> (Map_DB_Service_Result, u64),
	restore_captured:       proc(token: u64) -> Map_DB_Service_Result,
	discard_captured:       proc(token: u64) -> Map_DB_Service_Result,
	pick_ray: proc(
		origin: [3]f32,
		direction: [3]f32,
		max_distance: f32,
	) -> (entity_index: u32, found: bool),

	// Hierarchy reads for the Folder Tree: fill `out` with entity indices and
	// return the total count, writing at most `capacity` entries.
	roots: proc(out: [^]u32, capacity: u32) -> u32,
	children: proc(entity_index: u32, out: [^]u32, capacity: u32) -> u32,
}

// Module's direct handle to the service struct, read by every vtable proc.
// Cleared during teardown so a stale pointer never escapes.
@(private)
MAPDB_GLOBAL_SERVICE_PTR: ^Map_DB_Service

mapdb_runtime :: proc() -> (^Map_DB_Runtime_State, bool) {
	if MAPDB_GLOBAL_SERVICE_PTR == nil || MAPDB_GLOBAL_SERVICE_PTR.instance == nil {
		log.warn("[MapDB] vtable called before service registration (or after teardown)")
		return nil, false
	}
	return cast(^Map_DB_Runtime_State)MAPDB_GLOBAL_SERVICE_PTR.instance, true
}

// project_chunk_size cells times cell_size metres, via Core.spatial_chunk_edge.
// Returns 0 when Project_Settings is not populated; callers must handle 0.
project_chunk_size_get :: proc() -> f32 {
	ps := mapdb_project_settings()
	if ps == nil do return 0
	return Core.spatial_chunk_edge(ps.spatial_settings.chunk_size, ps.spatial_settings.cell_size)
}

// Builds the vtable and registers it through Core's component registration API.
// Returns false when that API is absent (bmap_baker links BF_MapDB statically
// and never calls Engine.init); the bake procs still work directly.
register_mapdb_service :: proc(ctx: ^Core.Lib_Context) -> bool {
	if ctx == nil do return false

	api_raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_COMPONENT_REGISTRATION,
		Core.COMPONENT_REGISTRATION_API_VERSION,
	)
	if api_raw == nil {
		log.info("[MapDB] no component_registration interface; service registration skipped (likely static link)")
		return false
	}
	api := cast(^Core.Component_Registration_API)api_raw

	runtime := new(Map_DB_Runtime_State, context.allocator)
	if runtime == nil {
		log.error("[MapDB] failed to allocate Map_DB_Runtime_State")
		return false
	}
	runtime^ = Map_DB_Runtime_State{
		allocator    = context.allocator,
		dirty_chunks = make(map[ECS.Chunk_ID]bool, context.allocator),
		detached     = make(map[u64]Detached_Subtree, context.allocator),
		next_detach_token = 1,
	}

	service := new(Map_DB_Service, context.allocator)
	if service == nil {
		log.error("[MapDB] failed to allocate Map_DB_Service")
		free(runtime)
		return false
	}
	service^ = Map_DB_Service{
		instance           = cast(rawptr)runtime,
		destroy            = mapdb_service_destroy,
		bake_gltf_to_file  = mapdb_bake_gltf_to_file,
		load_bmap          = mapdb_load_bmap,
		release            = mapdb_release,
		stream_all         = mapdb_stream_all,
		project_chunk_size = mapdb_project_chunk_size,
		has_map            = mapdb_has_map,
		save_bmap          = mapdb_save_bmap,
		current_bmap_path  = mapdb_current_bmap_path,
		add_entity         = mapdb_add_entity,
		remove_entity      = mapdb_remove_entity,
		set_entity_transform = mapdb_set_entity_transform,
		set_entity_name    = mapdb_set_entity_name,
		set_entity_parent  = mapdb_set_entity_parent,
		find_entity        = mapdb_find_entity,
		new_bmap           = mapdb_new_bmap,
		get_entity             = mapdb_get_entity,
		add_entity_at          = mapdb_add_entity_at,
		remove_entity_captured = mapdb_remove_entity_captured,
		restore_captured       = mapdb_restore_captured,
		discard_captured       = mapdb_discard_captured,
		pick_ray               = mapdb_pick_ray,
		roots                  = mapdb_roots,
		children               = mapdb_children,
	}

	sreg := Core.Service_Registration{
		name     = MAPDB_SERVICE_NAME,
		instance = cast(rawptr)service,
		destroy  = mapdb_service_destroy_wrapper,
	}
	if !api.add_service(ctx, sreg) {
		log.error("[MapDB] failed to register BF_MapDB.Service")
		free(runtime)
		free(service)
		return false
	}

	MAPDB_GLOBAL_SERVICE_PTR = service
	log.info("[MapDB] service registered (BF_MapDB.Service)")
	return true
}

mapdb_service_destroy_wrapper :: proc(instance: rawptr) {
	if instance == nil do return
	s := cast(^Map_DB_Service)instance
	if s.destroy != nil do s.destroy(s.instance)
	MAPDB_GLOBAL_SERVICE_PTR = nil
	free(s)
}

mapdb_service_destroy :: proc(instance: rawptr) {
	if instance == nil do return
	r := cast(^Map_DB_Runtime_State)instance
	mapdb_runtime_destroy(r)
	free(r)
}

// Tears down the current map without freeing the runtime struct itself.
mapdb_runtime_destroy :: proc(r: ^Map_DB_Runtime_State) {
	if r == nil do return
	mapdb_release_runtime_state(r)
	delete(r.dirty_chunks)
	delete(r.detached)
	r.detached = nil
	r^ = Map_DB_Runtime_State{}
}

// Public so bmap_baker can call it directly without a Service_Registry
// roundtrip; the same proc is the vtable entry when loaded as a DLL.
mapdb_bake_gltf_to_file :: proc(gltf_path, bmap_path, map_name: string) -> Map_DB_Service_Result {
	chunk_size := project_chunk_size_get()
	if chunk_size <= 0 {
		return err_result(
			.Invalid_Path,
			"project_chunk_size is not configured; set [spatial_settings] in project.toml",
		)
	}
	if len(gltf_path) == 0 || len(bmap_path) == 0 {
		return err_result(.Invalid_Path, "empty gltf_path or bmap_path")
	}
	if !os.exists(gltf_path) {
		return err_result(.Invalid_Path, fmt.tprintf("GLTF not found: %s", gltf_path))
	}

	// 1. Parse the GLTF.
	gltf: GLTF_Document
	gltf_document_init(&gltf)
	defer gltf_document_destroy(&gltf)

	parse_res := gltf_parse_file(gltf_path, &gltf)
	if parse_res.error != .None {
		return err_result(
			.Bad_Format,
			fmt.tprintf("gltf_parse_file(%s): %v", gltf_path, parse_res.error),
		)
	}

	// 2. Import into a transient Map_DB_Document.
	doc := new(Map_DB_Document, context.allocator)
	if doc == nil {
		return err_result(.IO_Error, "alloc(doc) failed")
	}
	defer free(doc)
	doc^ = Map_DB_Document{}
	map_db_init(doc)

	settings := IMPORT_DEFAULT_SETTINGS
	settings.chunk_size = chunk_size
	settings.generator  = "BF_MapDB.BakeService"
	settings.generator_version = "0.0.1"

	imp := map_db_import_gltf(doc, &gltf, settings)
	if imp.error != .None {
		return err_result(
			.Bad_Format,
			fmt.tprintf("map_db_import_gltf: %v (%s)", imp.error, imp.message),
		)
	}
	_ = map_db_register_assets(doc)

	// 3. Stamp the map name (the importer leaves metadata.name empty).
	if len(map_name) > 0 {
		doc.metadata.name = strings_clone_to(map_name, context.allocator)
	}

	// 4. Write.
	save_res := bmap_save_to_file(doc, bmap_path)
	if save_res.error != .None {
		return err_result(
			.IO_Error,
			fmt.tprintf("bmap_save_to_file(%s): %v (%s)", bmap_path, save_res.error, save_res.message),
		)
	}

	log.infof(
		"[MapDB] baked %d entities / %d chunks / %d assets -> %s (chunk_size=%.2f)",
		len(doc.entities), len(doc.chunks), len(doc.assets),
		bmap_path, chunk_size,
	)
	return ok_result()
}

// Verifies that the active ECS world's chunk_index.chunk_size matches the
// project-authoritative value.
require_runtime_chunk_size :: proc() -> (Map_DB_Service_Error, string) {
	ps_chunk := project_chunk_size_get()
	if ps_chunk <= 0 {
		return .World_Mismatch, "project chunk_size is not configured"
	}

	world_raw := mapdb_ecs_world()
	if world_raw == nil {
		return .World_Mismatch, "ECS world not available; is BF_ECS loaded?"
	}
	world := cast(^ECS.World)world_raw
	idx := ECS.world_chunk_index(world)
	if idx == nil {
		return .World_Mismatch, "ECS world chunk_index is not initialised"
	}
	if idx.settings.chunk_size <= 0 {
		return .World_Mismatch, fmt.tprintf(
			"ECS world chunk_index.chunk_size=0 (project says %.2f)", ps_chunk,
		)
	}
	if idx.settings.chunk_size != ps_chunk {
		return .World_Mismatch, fmt.tprintf(
			"world chunk_index.chunk_size=%.2f != project %.2f; rebuild the world from project settings",
			idx.settings.chunk_size, ps_chunk,
		)
	}
	return .None, ""
}

mapdb_load_bmap :: proc(bmap_path, map_name: string) -> Map_DB_Handle {
	r, ok := mapdb_runtime()
	if !ok do return MAP_DB_HANDLE_INVALID
	if r.has_map {
		log.warn("[MapDB] load_bmap: a map is already loaded; release first")
		return MAP_DB_HANDLE_INVALID
	}
	if len(bmap_path) == 0 {
		log.warn("[MapDB] load_bmap: empty path")
		return MAP_DB_HANDLE_INVALID
	}
	if !os.exists(bmap_path) {
		log.warnf("[MapDB] load_bmap: %s not found", bmap_path)
		return MAP_DB_HANDLE_INVALID
	}

	// Chunk-size authority: world MUST agree with project settings.
	if err, msg := require_runtime_chunk_size(); err != .None {
		log.errorf("[MapDB] load_bmap aborted: %s", msg)
		return MAP_DB_HANDLE_INVALID
	}

	// Initialise the doc arena so every document-owned string lives in one
	// wipe-on-release bucket.
	if err := virtual.arena_init_growing(&r.doc_arena); err != nil {
		log.errorf("[MapDB] load_bmap: arena_init_growing failed: %v", err)
		return MAP_DB_HANDLE_INVALID
	}
	doc_alloc := virtual.arena_allocator(&r.doc_arena)

	r.doc = Map_DB_Document{allocator = doc_alloc}
	map_db_init(&r.doc, doc_alloc)

	load_res := bmap_load_from_file(&r.doc, bmap_path)
	if load_res.error != .None {
		log.errorf("[MapDB] bmap_load_from_file(%s): %v (%s)",
			bmap_path, load_res.error, load_res.message)
		mapdb_release_runtime_state(r)
		return MAP_DB_HANDLE_INVALID
	}

	// Stamp the project chunk_size so the persistent record agrees with the
	// world it was baked into.
	r.doc.metadata.chunk_size = project_chunk_size_get()

	if len(map_name) > 0 {
		r.doc.metadata.name = strings_clone_to(map_name, doc_alloc)
	}

	// Build the streamer against the active ECS world.
	world_raw := mapdb_ecs_world()
	if world_raw == nil {
		log.error("[MapDB] load_bmap: ECS world disappeared mid-load")
		mapdb_release_runtime_state(r)
		return MAP_DB_HANDLE_INVALID
	}
	world := cast(^ECS.World)world_raw

	streamer := new(Map_DB_Streamer, r.allocator)
	if streamer == nil {
		log.error("[MapDB] load_bmap: alloc(streamer) failed")
		mapdb_release_runtime_state(r)
		return MAP_DB_HANDLE_INVALID
	}

	strm_settings := mapdb_streamer_settings(project_chunk_size_get())

	if !map_db_streamer_init(streamer, world, &r.doc, strm_settings, doc_alloc) {
		log.error("[MapDB] load_bmap: map_db_streamer_init failed")
		free(streamer, r.allocator)
		mapdb_release_runtime_state(r)
		return MAP_DB_HANDLE_INVALID
	}
	r.streamer = streamer
	r.has_map = true
	r.bmap_path = strings_clone_to(bmap_path, r.allocator)
	r.handle_gen += 1

	log.infof(
		"[MapDB] loaded %d entities / %d chunks / %d assets from %s",
		len(r.doc.entities), len(r.doc.chunks), len(r.doc.assets), bmap_path,
	)
	return Map_DB_Handle(r.handle_gen)
}

// Clones `s` with an explicit allocator (the doc arena for document strings).
@(private)
strings_clone_to :: proc(s: string, allocator: mem.Allocator) -> string {
	out, err := mem.alloc_bytes(len(s), 1, allocator)
	if err != nil do return ""
	copy(out, s)
	return string(out)
}

@(private)
mapdb_detached_clear :: proc(r: ^Map_DB_Runtime_State) {
	if r == nil do return
	for _, subtree in r.detached {
		delete(subtree.records, r.allocator)
	}
	clear(&r.detached)
}

// Tears down the doc, arena and streamer without touching the runtime struct.
@(private)
mapdb_release_runtime_state :: proc(r: ^Map_DB_Runtime_State) {
	if r == nil do return
	mapdb_detached_clear(r)
	if r.streamer != nil {
		map_db_streamer_destroy(r.streamer)
		free(r.streamer, r.allocator)
		r.streamer = nil
	}
	map_db_destroy(&r.doc)
	virtual.arena_destroy(&r.doc_arena)
	if len(r.bmap_path) > 0 {
		delete(r.bmap_path, r.allocator)
		r.bmap_path = ""
	}
	r.has_map = false
	clear(&r.dirty_chunks)
}

mapdb_release :: proc() -> Map_DB_Service_Result {
	r, ok := mapdb_runtime()
	if !ok do return err_result(.Not_Loaded, "service unavailable")
	if !r.has_map do return ok_result()
	mapdb_release_runtime_state(r)
	log.info("[MapDB] released current map")
	return ok_result()
}

// Replaces the loaded document with an empty untitled one. Metadata is seeded
// from the project; bmap_path stays empty so the first save is a Save As.
mapdb_new_bmap :: proc() -> Map_DB_Service_Result {
	r, ok := mapdb_runtime()
	if !ok do return err_result(.Not_Loaded, "service unavailable")

	if err, msg := require_runtime_chunk_size(); err != .None {
		return err_result(err, msg)
	}
	chunk_size := project_chunk_size_get()

	if r.has_map do mapdb_release_runtime_state(r)

	if err := virtual.arena_init_growing(&r.doc_arena); err != nil {
		return err_result(.IO_Error, fmt.tprintf("arena_init_growing: %v", err))
	}
	doc_alloc := virtual.arena_allocator(&r.doc_arena)
	r.doc = Map_DB_Document{allocator = doc_alloc}
	map_db_init(&r.doc, doc_alloc)

	name := "Untitled"
	if ps := mapdb_project_settings(); ps != nil && len(ps.project_name) > 0 {
		name = ps.project_name
	}
	r.doc.metadata.name          = strings_clone_to(name, doc_alloc)
	r.doc.metadata.source_format = strings_clone_to("Editor", doc_alloc)
	r.doc.metadata.chunk_size    = chunk_size
	r.project_chunk_size         = chunk_size

	world_raw := mapdb_ecs_world()
	if world_raw == nil {
		mapdb_release_runtime_state(r)
		return err_result(.World_Mismatch, "ECS world disappeared while creating the level")
	}
	world := cast(^ECS.World)world_raw

	streamer := new(Map_DB_Streamer, r.allocator)
	if streamer == nil {
		mapdb_release_runtime_state(r)
		return err_result(.IO_Error, "alloc(streamer) failed")
	}
	strm_settings := mapdb_streamer_settings(chunk_size)
	if !map_db_streamer_init(streamer, world, &r.doc, strm_settings, doc_alloc) {
		free(streamer, r.allocator)
		mapdb_release_runtime_state(r)
		return err_result(.Bad_Format, "map_db_streamer_init failed")
	}

	r.streamer = streamer
	r.has_map  = true
	r.handle_gen += 1
	log.infof("[MapDB] new empty level (chunk_size=%.2f)", chunk_size)
	return ok_result()
}

@(private)
mapdb_streamer_settings :: proc(chunk_size: f32) -> Map_DB_Streamer_Settings {
	settings := MAP_DB_STREAMER_DEFAULT_SETTINGS
	settings.chunk_size         = chunk_size
	settings.require_chunk_size = true // the project's value is authoritative
	settings.auto_activate      = true
	return settings
}

// Returns the runtime + "no map loaded" result in one step.
@(private)
mapdb_loaded_runtime :: proc() -> (^Map_DB_Runtime_State, Map_DB_Service_Result, bool) {
	r, ok := mapdb_runtime()
	if !ok do return nil, err_result(.Not_Loaded, "service unavailable"), false
	if !r.has_map do return nil, err_result(.Not_Loaded, "no map loaded"), false
	return r, {}, true
}

mapdb_get_entity :: proc(
	entity_index: u32,
	out: ^Core.Map_DB_Entity_Info,
) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	return map_db_mutation_get(&r.doc, entity_index, out)
}

mapdb_add_entity_at :: proc(
	entity_index: u32,
	desc: Core.Map_DB_Entity_Desc,
) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	return map_db_mutation_add_at(&r.doc, entity_index, desc, &r.dirty_chunks)
}

mapdb_remove_entity_captured :: proc(entity_index: u32) -> (Map_DB_Service_Result, u64) {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res, 0

	del_res, records := map_db_mutation_detach(&r.doc, entity_index, r.allocator, &r.dirty_chunks)
	if del_res.error != .None do return del_res, 0

	token := r.next_detach_token
	r.next_detach_token += 1
	r.detached[token] = Detached_Subtree{records = records}
	return ok_result(), token
}

mapdb_restore_captured :: proc(token: u64) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res

	subtree, exists := r.detached[token]
	if !exists do return err_result(.Not_Found, "captured subtree not found")
	restore_res := map_db_mutation_restore(&r.doc, subtree.records, &r.dirty_chunks)
	if restore_res.error != .None do return restore_res

	delete(subtree.records, r.allocator)
	delete_key(&r.detached, token)
	return ok_result()
}

mapdb_discard_captured :: proc(token: u64) -> Map_DB_Service_Result {
	r, ok := mapdb_runtime()
	if !ok do return err_result(.Not_Loaded, "service unavailable")

	subtree, exists := r.detached[token]
	if !exists do return err_result(.Not_Found, "captured subtree not found")
	delete(subtree.records, r.allocator)
	delete_key(&r.detached, token)
	return ok_result()
}

mapdb_pick_ray :: proc(
	origin: [3]f32,
	direction: [3]f32,
	max_distance: f32,
) -> (entity_index: u32, found: bool) {
	r, _, ok := mapdb_loaded_runtime()
	if !ok do return 0, false
	return map_db_mutation_pick_ray(&r.doc, origin, direction, max_distance)
}

mapdb_roots :: proc(out: [^]u32, capacity: u32) -> u32 {
	r, _, ok := mapdb_loaded_runtime()
	if !ok do return 0
	return map_db_mutation_roots(&r.doc, out, capacity)
}

mapdb_children :: proc(entity_index: u32, out: [^]u32, capacity: u32) -> u32 {
	r, _, ok := mapdb_loaded_runtime()
	if !ok do return 0
	return map_db_mutation_children(&r.doc, entity_index, out, capacity)
}

mapdb_stream_all :: proc() -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	if r.streamer == nil do return err_result(.Not_Loaded, "no streamer")

	strm := map_db_streamer_stream_all(r.streamer)
	if strm.error != .None {
		return err_result(.Bad_Format, strm.message)
	}
	log.infof(
		"[MapDB] streamed %d entities across %d chunks",
		strm.entities_touched, len(r.doc.chunks),
	)
	return ok_result()
}

mapdb_project_chunk_size :: proc() -> f32 {
	return project_chunk_size_get()
}

mapdb_has_map :: proc() -> bool {
	r, ok := mapdb_runtime()
	if !ok do return false
	return r.has_map
}

// Saves the loaded document. An empty `bmap_path` reuses the load path; saving
// elsewhere updates the recorded path (Save As). The write goes through a .tmp
// file and rename, falling back to an in-place write on Windows rename failure.
mapdb_save_bmap :: proc(bmap_path: string) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res

	path := bmap_path
	if len(path) == 0 do path = r.bmap_path
	if len(path) == 0 {
		return err_result(.Invalid_Path, "save_bmap: no path given and no path recorded on load")
	}

	buf, enc := bmap_save_to_bytes(&r.doc)
	if enc.error != .None {
		return err_result(
			.IO_Error,
			fmt.tprintf("bmap_save_to_bytes: %v (%s)", enc.error, enc.message),
		)
	}
	defer delete(buf)

	tmp_path := fmt.tprintf("%s.tmp", path)
	if err := os.write_entire_file(tmp_path, buf); err != nil {
		_ = os.remove(tmp_path)
		return err_result(.IO_Error, fmt.tprintf("write_entire_file %q: %v", tmp_path, err))
	}
	if err := os.rename(tmp_path, path); err != nil {
		_ = os.remove(path)
		if rename_err := os.rename(tmp_path, path); rename_err != nil {
			write_err := os.write_entire_file(path, buf)
			_ = os.remove(tmp_path)
			if write_err != nil {
				return err_result(.IO_Error, fmt.tprintf("save_bmap %q: %v", path, write_err))
			}
		}
	}

	if path != r.bmap_path {
		if len(r.bmap_path) > 0 do delete(r.bmap_path, r.allocator)
		r.bmap_path = strings_clone_to(path, r.allocator)
	}

	log.infof(
		"[MapDB] saved %d entities / %d chunks / %d assets to %s",
		len(r.doc.entities), len(r.doc.chunks), len(r.doc.assets), path,
	)
	return ok_result()
}

// The path recorded on load or on the last Save As. Borrowed from the runtime;
// valid until the map is released or the service unloads.
mapdb_current_bmap_path :: proc() -> string {
	r, ok := mapdb_runtime()
	if !ok do return ""
	return r.bmap_path
}

// Document mutation wrappers: loaded-map check + dirty chunk collection.

mapdb_add_entity :: proc(desc: Core.Map_DB_Entity_Desc) -> (Map_DB_Service_Result, u32) {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res, 0
	return map_db_mutation_add(&r.doc, desc, &r.dirty_chunks)
}

mapdb_remove_entity :: proc(entity_index: u32) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	return map_db_mutation_remove(&r.doc, entity_index, &r.dirty_chunks)
}

mapdb_set_entity_transform :: proc(
	entity_index: u32,
	transform: Core.Map_DB_Transform,
) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	return map_db_mutation_set_transform(&r.doc, entity_index, transform, &r.dirty_chunks)
}

mapdb_set_entity_name :: proc(entity_index: u32, name: string) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	return map_db_mutation_set_name(&r.doc, entity_index, name)
}

mapdb_set_entity_parent :: proc(
	entity_index: u32,
	parent: u32,
	has_parent: bool,
) -> Map_DB_Service_Result {
	r, res, ok := mapdb_loaded_runtime()
	if !ok do return res
	return map_db_mutation_set_parent(&r.doc, entity_index, parent, has_parent, &r.dirty_chunks)
}

mapdb_find_entity :: proc(name: string) -> (entity_index: u32, found: bool) {
	r, _, ok := mapdb_loaded_runtime()
	if !ok do return 0, false
	return map_db_mutation_find(&r.doc, name)
}
