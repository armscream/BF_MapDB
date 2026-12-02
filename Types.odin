// Engine/src/Modules/BF_MapDB/Types.odin
//
// Persistent map representation shared by the GLTF importer, the .bmap
// serializer and the editor's document mutations.
//
// Map_DB_Document mirrors the BF_ECS components that are persisted. Runtime
// state (GPU resource ids, chunk streaming lifecycle, command buffers) is
// deliberately not represented here.

package BF_MapDB

import "base:runtime"
import mth "../../Core/BF_Math"
import Core "../../Core"
import ECS "../BF_ECS"

// Asset identity is the same Core.Asset_ID BF_ECS uses at runtime.
Map_Asset_Entry :: struct {
	id:     ECS.Asset_ID,
	type:   Core.Asset_Type,
	source: string, // path/URI relative to the .bmap or source GLTF
	name:   string, // optional display name
}

// Persistent entity record. `parent` is a document slot (-1 for roots);
// siblings use document order.
Map_Entity :: struct {
	entity_index: u32, // dense, stable per map; runtime maps onto ODE Entity.ix
	name:         string,
	kind:         Map_Entity_Kind,
	parent:       int, // -1 if root
	children:     [dynamic]int,
	transform:    ECS.Transform_Local,
	has_transform: bool,
	world:        mth.Mat4,
	has_world:    bool,
	render_model: Map_Render_Model,
	has_render_model: bool,
	chunk:        ECS.Chunk_ID,
	has_chunk:    bool,
	bounds:       Map_Spatial_Bounds,
	has_bounds:   bool,
	spatial_state: ECS.Spatial_State,
	has_spatial_state: bool,
	asset_refs:   [dynamic]Map_Asset_Ref, // auxiliary asset links (materials etc.)
	tags:         [dynamic]string,        // optional string tags
}

Map_Entity_Kind :: enum u8 {
	Node,
	Mesh_Instance,
	Light,
	Audio_Source,
	Particle,
	Prefab,
	Custom,
}

Map_Render_Model :: struct {
	model_source: string,
	materials:    [dynamic]string, // one source per primitive slot
	flags:        ECS.Render_Instance_Flags,
}

Map_Spatial_Bounds :: struct {
	local: mth.AABB,
	world: mth.AABB,
}

Map_Asset_Ref :: struct {
	slot:     u16,
	asset_id: ECS.Asset_ID,
}

// Streaming lifecycle is intentionally not persisted; only the persistent
// shape is.
Map_Chunk :: struct {
	id:     ECS.Chunk_ID,
	name:   string,
	bounds: mth.AABB,
	flags:  ECS.Chunk_Flags,
	entities: [dynamic]u32, // Map_Entity.entity_index
}

Map_Metadata :: struct {
	name:           string,
	source_format:  string, // "GLTF" / "GLB" / "Editor"
	source_path:    string,
	generator:      string,
	generator_version: string,
	created_at_unix: i64,
	flags:          ECS.Map_Flags,
	chunk_size:     f32,
}

// This is what .bmap serializes. Every heap-owned slice hangs off
// `allocator` so map_db_destroy can free it.
Map_DB_Document :: struct {
	allocator: runtime.Allocator,
	metadata:  Map_Metadata,
	assets:    [dynamic]Map_Asset_Entry,
	entities:  [dynamic]Map_Entity,
	chunks:    [dynamic]Map_Chunk,
	// entity_index -> slot in `entities`.
	entity_by_index: map[u32]int,

	// Editor mutation bookkeeping (not serialized). `free_entity_indices`
	// recycles ids freed by remove_entity so repeated edits do not grow the
	// arena.
	next_entity_index:   u32,
	free_entity_indices: [dynamic]u32,
}

BMAP_MAGIC :: [4]u8{'B', 'M', 'A', 'P'}

// Bump the major on breaking layout changes. Additive changes (new optional
// sections, fields appended to existing sections) do not need a bump as long
// as readers consult the section table first.
BMAP_VERSION_MAJOR :: u32(1)
BMAP_VERSION_MINOR :: u32(0)
BMAP_VERSION_PATCH :: u32(0)

BMAP_VERSION :: u32(
	(BMAP_VERSION_MAJOR << 24) |
	(BMAP_VERSION_MINOR << 16) |
	(BMAP_VERSION_PATCH <<  0),
)

// Section ids are stable; new sections get new ids and older readers skip
// them.
BMAP_SECTION_NONE       :: u32(0)
BMAP_SECTION_STRINGS    :: u32(1)
BMAP_SECTION_METADATA   :: u32(2)
BMAP_SECTION_ASSETS     :: u32(3)
BMAP_SECTION_CHUNKS     :: u32(4)
BMAP_SECTION_ENTITIES   :: u32(5)
BMAP_SECTION_HIERARCHY  :: u32(6)
BMAP_SECTION_ENTITY_WORLD :: u32(7)

// On-disk section record; `length` counts payload bytes only.
BMAP_Section_Header :: struct {
	id:     u32,
	length: u32,
	flags:  u32,
}

// On-disk file header, followed by the variable-length section table. Sections
// are laid out in declaration order after the table.
BMAP_Header :: struct {
	magic:    [4]u8,
	version:  u32,
	flags:    u32,
	section_count: u16,
	reserved: u16,
}

BMAP_FLAGS_NONE :: u32(0)
BMAP_FLAG_LITTLE_ENDIAN :: u32(1 << 0) // informational; readers assume LE
BMAP_FLAG_HAS_CHECKSUM   :: u32(1 << 1) // trailer is a 4-byte CRC32 of body bytes

map_db_init :: proc(doc: ^Map_DB_Document, allocator := context.allocator) {
	if doc == nil do return
	doc.allocator = allocator
	// Seed the collections so later appends do not fall back to the ambient
	// context allocator (which differs in a DLL worker and in arena-backed
	// tests).
	doc.assets             = make([dynamic]Map_Asset_Entry, 0, allocator)
	doc.entities           = make([dynamic]Map_Entity, 0, allocator)
	doc.chunks             = make([dynamic]Map_Chunk, 0, allocator)
	doc.free_entity_indices = make([dynamic]u32, 0, allocator)
	doc.entity_by_index    = make(map[u32]int, allocator)
}

@(private)
map_db_release_nested_storage :: proc(doc: ^Map_DB_Document) {
	for &e in doc.entities {
		delete(e.render_model.materials)
		delete(e.children)
		delete(e.asset_refs)
		delete(e.tags)
	}
	for &c in doc.chunks {
		delete(c.entities)
	}
}

map_db_destroy :: proc(doc: ^Map_DB_Document) {
	if doc == nil do return
	map_db_release_nested_storage(doc)
	delete(doc.entities)
	delete(doc.assets)
	delete(doc.chunks)
	delete(doc.entity_by_index)
	delete(doc.free_entity_indices)
	doc^ = {}
}

map_db_reset :: proc(doc: ^Map_DB_Document) {
	if doc == nil do return
	map_db_release_nested_storage(doc)
	clear(&doc.entities)
	clear(&doc.assets)
	clear(&doc.chunks)
	clear(&doc.entity_by_index)
	clear(&doc.free_entity_indices)
	doc.next_entity_index = 0
	doc.metadata = {}
}

// The first registered asset gets Asset_ID(1), so Asset_ID(0) keeps meaning
// "invalid / unset". Duplicate `source` + `type` returns the existing id.
map_db_register_asset :: proc(
	doc: ^Map_DB_Document,
	source: string,
	type: Core.Asset_Type,
	name: string = "",
) -> ECS.Asset_ID {
	if doc == nil || len(source) == 0 do return Core.ASSET_INVALID
	if existing := map_db_find_asset(doc, source, type); existing != Core.ASSET_INVALID {
		return existing
	}
	id := ECS.Asset_ID(u32(len(doc.assets)) + 1)
	append(&doc.assets, Map_Asset_Entry {
		id     = id,
		type   = type,
		source = source,
		name   = name,
	})
	return id
}

map_db_find_asset :: proc(
	doc: ^Map_DB_Document,
	source: string,
	type: Core.Asset_Type,
) -> ECS.Asset_ID {
	if doc == nil || len(source) == 0 do return Core.ASSET_INVALID
	for a, i in doc.assets {
		if a.source == source && a.type == type {
			return ECS.Asset_ID(u32(i) + 1)
		}
	}
	return Core.ASSET_INVALID
}

map_db_find_entity :: proc(doc: ^Map_DB_Document, entity_index: u32) -> int {
	if doc == nil do return -1
	idx, ok := doc.entity_by_index[entity_index]
	if !ok do return -1
	return idx
}

map_db_find_chunk :: proc(doc: ^Map_DB_Document, id: ECS.Chunk_ID) -> int {
	if doc == nil do return -1
	for c, i in doc.chunks {
		if c.id == id do return i
	}
	return -1
}
