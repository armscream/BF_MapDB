// Engine/src/Modules/BF_MapDB/Import.odin
//
// GLTF_Document -> Map_DB_Document conversion. Each node becomes a map entity
// carrying Transform_Local, Render_Model, chunk membership and Spatial_State;
// hierarchy is preserved through parent / children document slots.

package BF_MapDB

import "core:fmt"
import "core:math"
import "core:strings"
import "base:runtime"
import gltf "../../dependencies/gltf"
import mth "../../Core/BF_Math"

import ECS "../BF_ECS"

Import_Settings :: struct {
	// World-space size of one chunk edge.
	chunk_size:        f32,
	map_flags:         ECS.Map_Flags,
	generator:         string,
	generator_version: string,
}

IMPORT_DEFAULT_SETTINGS :: Import_Settings {
	chunk_size        = 64.0,
	map_flags         = {.Persistent, .Runtime},
	generator         = "BF_MapDB.GLTFImporter",
	generator_version = "0.0.1",
}

Import_Stats :: struct {
	nodes_visited:    int,
	entities_emitted: int,
	meshes_referenced: int,
	materials_referenced: int,
	chunks_touched:   int,
}

Import_Result :: struct {
	error:   Import_Error,
	message: string,
	stats:   Import_Stats,
}

Import_Error :: enum {
	None,
	Bad_Input,
	Empty_Scene,
}

// Clears `doc` via map_db_reset, then imports the default (or first) scene.
map_db_import_gltf :: proc(
	doc: ^Map_DB_Document,
	gltf: ^GLTF_Document,
	settings := IMPORT_DEFAULT_SETTINGS,
) -> Import_Result {
	result: Import_Result
	if doc == nil || gltf == nil {
		result.error   = .Bad_Input
		result.message = "nil doc or gltf"
		return result
	}

	old_allocator := context.allocator
	context.allocator = doc.allocator
	defer context.allocator = old_allocator

	map_db_reset(doc)
	// Metadata strings are document-owned too: the doc must outlive the GLTF
	// document and the caller's settings storage.
	doc.metadata.flags          = settings.map_flags
	doc.metadata.chunk_size     = settings.chunk_size
	doc.metadata.generator      = strings_clone_to(settings.generator, doc.allocator)
	doc.metadata.generator_version = strings_clone_to(settings.generator_version, doc.allocator)
	doc.metadata.source_format  = gltf.source_format == .GLB ? "GLB" : "GLTF"
	doc.metadata.source_path    = strings_clone_to(gltf.source_path, doc.allocator)

	// Choose the scene to import: default scene if present, else the first.
	if len(gltf.scenes) == 0 {
		result.error   = .Empty_Scene
		result.message = "GLTF document has no scenes"
		return result
	}
	scene_index := 0
	if gltf.default_scene >= 0 && gltf.default_scene < len(gltf.scenes) {
		scene_index = gltf.default_scene
	}
	scene_root_nodes := gltf.scenes[scene_index].nodes[:]

	visited := make([dynamic]bool, len(gltf.nodes), doc.allocator)
	defer delete(visited)

	for ri in scene_root_nodes {
		import_walk_node(doc, gltf, ri, -1, visited, settings, &result.stats, mth.MAT4_IDENTITY)
	}

	return result
}

@(private)
import_walk_node :: proc(
	doc: ^Map_DB_Document,
	gltf: ^GLTF_Document,
	node_index: int,
	parent_entity_index: int,
	visited: [dynamic]bool,
	settings: Import_Settings,
	stats: ^Import_Stats,
	parent_world: mth.Mat4,
) {
	if node_index < 0 || node_index >= len(gltf.nodes) do return
	if visited[node_index] do return
	visited[node_index] = true
	stats.nodes_visited += 1

	n := &gltf.nodes[node_index]

	my_index := len(doc.entities)

	// Every document string is cloned into the doc arena so the Map_DB outlives
	// the GLTF_Document it was imported from.
	e := Map_Entity {
		entity_index = u32(my_index),
		name         = strings_clone_to(n.name, doc.allocator),
		parent       = parent_entity_index,
	}

	e.has_transform = true
	e.transform.position = {n.translation[0], n.translation[1], n.translation[2]}
	e.transform.rotation = quaternion_from_gltf(n.rotation)
	e.transform.scale    = {n.scale[0], n.scale[1], n.scale[2]}
	if n.has_matrix {
		pos, rot, scale := mth.mat4_decompose_trs(n.matrix_data)
		e.transform = ECS.Transform_Local{position = pos, rotation = rot, scale = scale}
	}

	world := mth.mat4_mul(
		parent_world,
		mth.mat4_from_trs(e.transform.position, e.transform.rotation, e.transform.scale),
	)
	e.world = world
	e.has_world = true

	if n.mesh >= 0 && n.mesh < len(gltf.meshes) {
		mesh := &gltf.meshes[n.mesh]
		e.kind             = .Mesh_Instance
		e.has_render_model = true
		e.render_model.model_source = import_mesh_source(gltf, mesh, n.mesh, doc.allocator)
		stats.meshes_referenced += 1
		for _ in mesh.primitives {
			append(&e.render_model.materials, import_material_source())
			stats.materials_referenced += 1
		}
		e.render_model.flags = import_instance_flags(n.name)
	}

	// Chunk membership comes from the WORLD position: a parent transform would
	// otherwise place the entity in the wrong chunk and chunk-level culling
	// would reject it. Meshless nodes still get a chunk so spatial queries can
	// find the empty parent.
	if settings.chunk_size > 0 {
		e.has_chunk = true
		e.chunk = ECS.chunk_calculate_from_position(
			{world[12], world[13], world[14]},
			settings.chunk_size,
		)
	}

	e.has_spatial_state = true
	if e.kind == .Mesh_Instance {
		e.spatial_state.flags = {.Active, .Visible}
	} else {
		e.spatial_state.flags = {.Active}
	}

	append(&doc.entities, e)
	stats.entities_emitted += 1
	doc.entity_by_index[e.entity_index] = my_index

	if e.has_chunk {
		import_record_chunk_membership(doc, u32(my_index), e.chunk, stats)
	}

	if parent_entity_index >= 0 && parent_entity_index < len(doc.entities) {
		append(&doc.entities[parent_entity_index].children, my_index)
	}

	for ci in n.children {
		import_walk_node(doc, gltf, ci, my_index, visited, settings, stats, world)
	}
}

@(private = "package")
import_instance_flags :: proc(name: string) -> ECS.Render_Instance_Flags {
	if strings.has_prefix(name, "dynamic_") || strings.has_prefix(name, "dyn_") {
		return {.Dynamic, .Visible}
	}
	return {.Static, .Visible}
}

// Builds "models/<stem>.bmodel" directly in `allocator` (the doc arena), with
// no temp-allocator intermediate, so the result is document-owned.
@(private)
import_mesh_source :: proc(
	gltf: ^GLTF_Document,
	mesh: ^GLTF_Mesh,
	index: int,
	allocator: runtime.Allocator,
) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "models/")
	if len(mesh.name) > 0 {
		strings.write_string(&b, sanitize_asset_name(mesh.name, allocator))
	} else {
		strings.write_string(&b, sanitize_asset_name(base_name(gltf.source_path), allocator))
		fmt.sbprintf(&b, "_m%d", index)
	}
	strings.write_string(&b, ".bmodel")
	return strings.to_string(b)
}

@(private)
sanitize_asset_name :: proc(name: string, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	for c in name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
			strings.write_byte(&b, u8(c))
		case ' ', '.', '/', '\\', ':':
			strings.write_byte(&b, '_')
		case:
		}
	}
	if strings.builder_len(b) == 0 do strings.write_byte(&b, 'u')
	return strings.to_string(b)
}

@(private)
import_material_source :: proc() -> string {
	// The texture baker writes one shared material table for every material.
	return "materials/materials.bmat"
}

@(private)
base_name :: proc(path: string) -> string {
	if path == "" do return "map"
	base := path
	if slash := strings.last_index_byte(path, '/'); slash >= 0 do base = path[slash+1:]
	if bslash := strings.last_index_byte(base, '\\'); bslash >= 0 do base = base[bslash+1:]
	if dot := strings.last_index_byte(base, '.'); dot > 0 do base = base[:dot]
	if len(base) == 0 do return "map"
	return base
}

@(private)
import_record_chunk_membership :: proc(
	doc: ^Map_DB_Document,
	entity_index: u32,
	id: ECS.Chunk_ID,
	stats: ^Import_Stats,
) {
	// Chunk id 0 is a valid origin chunk, so always register the entity.
	idx := map_db_find_chunk(doc, id)
	if idx < 0 {
		bounds := ECS.chunk_calculate_bounds(id, doc.metadata.chunk_size)
		// Format into a stack buffer, then clone once into the doc arena: no temp
		// allocation and the chunk name is document-owned.
		name_buf: [32]u8
		name_str := fmt.bprintf(name_buf[:], "chunk_%016X", u64(id))
		c := Map_Chunk {
			id      = id,
			name    = strings_clone_to(name_str, doc.allocator),
			bounds  = bounds,
			flags   = {.Persistent, .Streamable, .Baked},
		}
		append(&doc.chunks, c)
		idx = len(doc.chunks) - 1
		if doc.chunk_by_id == nil {
			doc.chunk_by_id = make(map[ECS.Chunk_ID]int, doc.allocator)
		}
		doc.chunk_by_id[id] = idx
		stats.chunks_touched += 1
	}
	append(&doc.chunks[idx].entities, entity_index)
}

// Matrix / quaternion conversion.


@(private)
quaternion_from_gltf :: proc(gltf_q: [4]f32) -> quaternion128 {
	x := gltf_q[0]
	y := gltf_q[1]
	z := gltf_q[2]
	w := gltf_q[3]
	// GLTF is xyzw; the quaternion() builtin expects (w, x, y, z).
	q := quaternion(w = w, x = x, y = y, z = z)
	// Normalize defensively.
	raw := (cast(^runtime.Raw_Quaternion128)&q)
	len := math.sqrt(raw.real * raw.real + raw.imag * raw.imag + raw.jmag * raw.jmag + raw.kmag * raw.kmag)
	if len > 0 {
		raw.real /= len
		raw.imag /= len
		raw.jmag /= len
		raw.kmag /= len
	}
	return q
}

// Register every asset referenced by the document after import. Returns the
// number of assets processed; map_db_register_asset is idempotent.
map_db_register_assets :: proc(doc: ^Map_DB_Document) -> int {
	if doc == nil do return 0
	old_allocator := context.allocator
	context.allocator = doc.allocator
	defer context.allocator = old_allocator
	n := 0
	for &e in doc.entities {
		if !e.has_render_model do continue
		if len(e.render_model.model_source) > 0 {
			_ = map_db_register_asset(doc, e.render_model.model_source, .Model, e.name)
			n += 1
		}
		for mat in e.render_model.materials {
			if len(mat) == 0 do continue
			_ = map_db_register_asset(doc, mat, .Material, "")
			n += 1
		}
	}
	return n
}
GLB_Magic          :: gltf.GLB_Magic
GLB_Version        :: gltf.GLB_Version
GLB_Header_Size    :: gltf.GLB_Header_Size
GLB_Header         :: gltf.GLB_Header
GLTF_Source_Format :: gltf.GLTF_Source_Format
GLTF_Document      :: gltf.GLTF_Document
GLTF_Component_Type :: gltf.GLTF_Component_Type
GLTF_Type          :: gltf.GLTF_Type
GLTF_Primitive_Mode :: gltf.GLTF_Primitive_Mode
GLTF_Accessor      :: gltf.GLTF_Accessor
GLTF_Buffer_View   :: gltf.GLTF_Buffer_View
GLTF_Buffer        :: gltf.GLTF_Buffer
GLTF_Image         :: gltf.GLTF_Image
GLTF_Sampler       :: gltf.GLTF_Sampler
GLTF_Texture       :: gltf.GLTF_Texture
GLTF_Material_PBR  :: gltf.GLTF_Material_PBR
GLTF_Material      :: gltf.GLTF_Material
GLTF_Primitive_Attribute :: gltf.GLTF_Primitive_Attribute
GLTF_Primitive     :: gltf.GLTF_Primitive
GLTF_Mesh          :: gltf.GLTF_Mesh
GLTF_Node          :: gltf.GLTF_Node
GLTF_Scene         :: gltf.GLTF_Scene
GLTF_Asset_Info    :: gltf.GLTF_Asset_Info
GLTF_Animation     :: gltf.GLTF_Animation
GLTF_Animation_Sampler :: gltf.GLTF_Animation_Sampler
GLTF_Animation_Channel  :: gltf.GLTF_Animation_Channel
GLTF_Animation_Path     :: gltf.GLTF_Animation_Path
GLTF_Animation_Interpolation :: gltf.GLTF_Animation_Interpolation

GLTF_Parse_Error   :: gltf.GLTF_Parse_Error
GLTF_Parse_Result  :: gltf.GLTF_Parse_Result

gltf_document_init    :: proc { gltf.gltf_document_init }
gltf_document_destroy :: proc { gltf.gltf_document_destroy }
gltf_parse_bytes      :: proc { gltf.gltf_parse_bytes }
gltf_parse_file       :: proc { gltf.gltf_parse_file }
gltf_detect_format    :: proc { gltf.gltf_detect_format }
gltf_accessor_bytes   :: proc { gltf.gltf_accessor_bytes }
gltf_accessor_component_size :: proc { gltf.gltf_accessor_component_size }
gltf_find_attribute    :: proc { gltf.gltf_find_attribute }
gltf_document_log_summary :: proc { gltf.gltf_document_log_summary }
