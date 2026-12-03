// Engine/src/Modules/BF_MapDB/BMAP.odin
//
// .bmap serializer / deserializer.
//
// All integer fields are little-endian. File layout:
//
//   BMAP_Header (16 bytes)   magic + version + flags + section_count
//   section table            N * BMAP_Section_Header (12 bytes each)
//   section payloads         in declaration order
//   CRC32 trailer            optional, present iff BMAP_FLAG_HAS_CHECKSUM
//
// Readers skip unknown section ids, tolerate minor / patch version drift and
// reject only a major mismatch. METADATA is required; HIERARCHY is required
// when ENTITIES is present.

package BF_MapDB

import "core:fmt"
import "core:hash"
import "core:log"
import "core:os"
import "core:strings"
import "base:runtime"
import mth "../../Core/BF_Math"
import Core "../../Core"
import ECS "../BF_ECS"

BMAP_Error :: enum {
	None,
	IO_Error,
	Bad_Magic,
	Bad_Version,
	Unsupported_Version,
	Bad_Section,
	Truncated,
	Bad_String_Table,
	Allocation_Failed,
	Bad_Checksum,
	Missing_Required_Section,
}

BMAP_Result :: struct {
	error:   BMAP_Error,
	message: string,
}

@(private)
bmap_err :: #force_inline proc(e: BMAP_Error, msg: string) -> BMAP_Result {
	return BMAP_Result{error = e, message = msg}
}

@(private)
w_u8  :: proc(buf: ^[dynamic]u8, v: u8)  { append(buf, v) }
@(private)
w_u16 :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v & 0xFF))
	append(buf, u8((v >> 8) & 0xFF))
}
@(private)
w_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8( v        & 0xFF))
	append(buf, u8((v >>  8) & 0xFF))
	append(buf, u8((v >> 16) & 0xFF))
	append(buf, u8((v >> 24) & 0xFF))
}
@(private)
w_u64 :: proc(buf: ^[dynamic]u8, v: u64) {
	append(buf, u8( v        & 0xFF))
	append(buf, u8((v >>  8) & 0xFF))
	append(buf, u8((v >> 16) & 0xFF))
	append(buf, u8((v >> 24) & 0xFF))
	append(buf, u8((v >> 32) & 0xFF))
	append(buf, u8((v >> 40) & 0xFF))
	append(buf, u8((v >> 48) & 0xFF))
	append(buf, u8((v >> 56) & 0xFF))
}
@(private)
w_i32 :: proc(buf: ^[dynamic]u8, v: i32) { w_u32(buf, cast(u32)v) }
@(private)
w_i64 :: proc(buf: ^[dynamic]u8, v: i64) { w_u64(buf, cast(u64)v) }
@(private)
w_f32 :: proc(buf: ^[dynamic]u8, v: f32) {
	w_u32(buf, transmute(u32)v)
}

@(private)
w_vec3 :: proc(buf: ^[dynamic]u8, v: mth.Vec3) {
	w_f32(buf, v.x)
	w_f32(buf, v.y)
	w_f32(buf, v.z)
}

@(private)
w_aabb :: proc(buf: ^[dynamic]u8, b: mth.AABB) {
	w_vec3(buf, b.min)
	w_vec3(buf, b.max)
}

@(private)
w_quat_xyzw :: proc(buf: ^[dynamic]u8, q: quaternion128) {
	w_f32(buf, q.x)
	w_f32(buf, q.y)
	w_f32(buf, q.z)
	w_f32(buf, q.w)
}

// Read the underlying byte of a bit_set (1-4 bytes for our schema); the
// caller picks the width.
@(private)
bitset_u8 :: proc(b: $T) -> u8 {
	v := b
	return (cast(^u8)&v)^
}

@(private)
r_u8  :: proc(r: ^Reader, v: ^u8)  -> bool {
	if r.pos + 1 > len(r.data) do return false
	v^ = r.data[r.pos]; r.pos += 1
	return true
}
@(private)
r_u16 :: proc(r: ^Reader, v: ^u16) -> bool {
	if r.pos + 2 > len(r.data) do return false
	b0 := u16(r.data[r.pos])
	b1 := u16(r.data[r.pos+1]) << 8
	v^ = b0 | b1
	r.pos += 2
	return true
}
@(private)
r_u32 :: proc(r: ^Reader, v: ^u32) -> bool {
	if r.pos + 4 > len(r.data) do return false
	b0 := u32(r.data[r.pos])
	b1 := u32(r.data[r.pos+1]) << 8
	b2 := u32(r.data[r.pos+2]) << 16
	b3 := u32(r.data[r.pos+3]) << 24
	v^ = b0 | b1 | b2 | b3
	r.pos += 4
	return true
}
@(private)
r_u64 :: proc(r: ^Reader, v: ^u64) -> bool {
	if r.pos + 8 > len(r.data) do return false
	b0 := u64(r.data[r.pos])
	b1 := u64(r.data[r.pos+1]) << 8
	b2 := u64(r.data[r.pos+2]) << 16
	b3 := u64(r.data[r.pos+3]) << 24
	b4 := u64(r.data[r.pos+4]) << 32
	b5 := u64(r.data[r.pos+5]) << 40
	b6 := u64(r.data[r.pos+6]) << 48
	b7 := u64(r.data[r.pos+7]) << 56
	v^ = b0 | b1 | b2 | b3 | b4 | b5 | b6 | b7
	r.pos += 8
	return true
}
@(private)
r_i32 :: proc(r: ^Reader, v: ^i32) -> bool { u: u32; if !r_u32(r, &u) do return false; v^ = cast(i32)u; return true }
@(private)
r_i64 :: proc(r: ^Reader, v: ^i64) -> bool { u: u64; if !r_u64(r, &u) do return false; v^ = cast(i64)u; return true }
@(private)
r_f32 :: proc(r: ^Reader, v: ^f32) -> bool { u: u32; if !r_u32(r, &u) do return false; v^ = transmute(f32)u; return true }
@(private)
r_str :: proc(r: ^Reader, allocator := context.allocator) -> (string, bool) {
	n: u32
	if !r_u32(r, &n) do return "", false
	if int(n) > len(r.data) - r.pos do return "", false
	s := strings.clone(string(r.data[r.pos:r.pos+int(n)]), allocator)
	r.pos += int(n)
	return s, true
}

@(private)
r_vec3 :: proc(r: ^Reader, v: ^mth.Vec3) -> bool {
	return r_f32(r, &v.x) && r_f32(r, &v.y) && r_f32(r, &v.z)
}

@(private)
r_quat_xyzw :: proc(r: ^Reader, q: ^quaternion128) -> bool {
	return r_f32(r, &q.x) && r_f32(r, &q.y) && r_f32(r, &q.z) && r_f32(r, &q.w)
}

@(private)
r_aabb :: proc(r: ^Reader, b: ^mth.AABB) -> bool {
	return r_vec3(r, &b.min) && r_vec3(r, &b.max)
}

Reader :: struct {
	data: []u8,
	pos:  int,
}

// Serializes `doc` to `path` (a .bmap file).
bmap_save_to_file :: proc(doc: ^Map_DB_Document, path: string) -> BMAP_Result {
	if doc == nil || len(path) == 0 {
		return bmap_err(.IO_Error, "nil doc or empty path")
	}

	buf, buf_err := bmap_save_to_bytes(doc)
	if buf_err.error != .None do return buf_err
	defer delete(buf)

	if err := os.write_entire_file(path, buf); err != nil {
		return bmap_err(.IO_Error, fmt.tprintf("write_entire_file %q: %v", path, err))
	}
	return {}
}

// Serializes `doc` into a freshly-allocated buffer owned by the caller.
bmap_save_to_bytes :: proc(doc: ^Map_DB_Document, allocator := context.allocator) -> ([]byte, BMAP_Result) {
	if doc == nil {
		return nil, bmap_err(.IO_Error, "nil doc")
	}

	old_allocator := context.allocator
	context.allocator = allocator
	defer context.allocator = old_allocator

	// Build string table first; every other section references it.
	strtab: [dynamic]string
	defer delete(strtab)
	strtab_index := make(map[string]u32, allocator)
	defer delete(strtab_index)
	bmap_string_table_build(doc, &strtab, &strtab_index)

	// Encode each section into a temporary buffer.
	meta_buf:     [dynamic]u8
	strings_buf:  [dynamic]u8
	assets_buf:   [dynamic]u8
	chunks_buf:   [dynamic]u8
	entities_buf: [dynamic]u8
	hier_buf:     [dynamic]u8
	world_buf:    [dynamic]u8

	// Reserve from element counts so the byte-at-a-time writers do not trigger
	// repeated growth reallocations on large documents.
	reserve(&meta_buf,     128)
	reserve(&strings_buf,  max(len(strtab) * 8, 64))
	reserve(&assets_buf,   max(len(doc.assets) * 20, 64))
	reserve(&chunks_buf,   max(len(doc.chunks) * 40, 64))
	reserve(&entities_buf, max(len(doc.entities) * 96, 256))
	reserve(&hier_buf,     max(len(doc.entities) * 8, 64))
	reserve(&world_buf,    max(len(doc.entities) * 80, 256))
	defer {
		delete(meta_buf)
		delete(strings_buf)
		delete(assets_buf)
		delete(chunks_buf)
		delete(entities_buf)
		delete(hier_buf)
		delete(world_buf)
	}

	bmap_encode_metadata(doc, &strtab_index, &meta_buf)
	bmap_encode_strings(strtab[:], &strings_buf)
	bmap_encode_assets(doc, &strtab_index, &assets_buf)
	bmap_encode_chunks(doc, &strtab_index, &chunks_buf)
	bmap_encode_entities(doc, &strtab_index, &entities_buf)
	bmap_encode_hierarchy(doc, &hier_buf)
	bmap_encode_entity_world(doc, &world_buf)

	payloads := [][]u8 {
		meta_buf[:],
		strings_buf[:],
		assets_buf[:],
		chunks_buf[:],
		entities_buf[:],
		hier_buf[:],
		world_buf[:],
	}
	section_ids := []u32 {
		BMAP_SECTION_METADATA,
		BMAP_SECTION_STRINGS,
		BMAP_SECTION_ASSETS,
		BMAP_SECTION_CHUNKS,
		BMAP_SECTION_ENTITIES,
		BMAP_SECTION_HIERARCHY,
		BMAP_SECTION_ENTITY_WORLD,
	}

	section_table_size := i64(len(payloads)) * size_of(BMAP_Section_Header)
	payload_size: i64
	for p in payloads do payload_size += i64(len(p))

	// We always write the CRC32 trailer so the file is integrity-checkable. It
	// covers bytes [header_size .. body_end).
	check_size  := i64(4)
	header_size := i64(size_of(BMAP_Header))
	total_size  := header_size + section_table_size + payload_size + check_size

	out, alloc_err := make([]byte, int(total_size), allocator)
	if alloc_err != nil {
		return nil, bmap_err(.Allocation_Failed, "make([]byte) failed")
	}

	hdr := cast(^BMAP_Header)raw_data(out)
	hdr.magic         = BMAP_MAGIC
	hdr.version       = BMAP_VERSION
	hdr.flags         = BMAP_FLAG_LITTLE_ENDIAN | BMAP_FLAG_HAS_CHECKSUM
	hdr.section_count = u16(len(payloads))
	hdr.reserved      = 0

	offset := header_size
	for p, i in payloads {
		sh := cast(^BMAP_Section_Header)raw_data(out[offset:])
		sh.id     = section_ids[i]
		sh.length = u32(len(p))
		sh.flags  = 0
		offset += size_of(BMAP_Section_Header)
		copy(out[offset:], p)
		offset += i64(len(p))
	}

	body_end := int(offset)

	body := out[header_size:body_end]
	sum  := hash.crc32(body)
	out[body_end + 0] = u8( sum        & 0xFF)
	out[body_end + 1] = u8((sum >>  8) & 0xFF)
	out[body_end + 2] = u8((sum >> 16) & 0xFF)
	out[body_end + 3] = u8((sum >> 24) & 0xFF)

	return out, {}
}

@(private)
bmap_section :: struct {
	id:      u32,
	payload: []byte,
}

bmap_load_from_file :: proc(doc: ^Map_DB_Document, path: string) -> BMAP_Result {
	if doc == nil || len(path) == 0 {
		return bmap_err(.IO_Error, "nil doc or empty path")
	}
	data, err := os.read_entire_file(path, doc.allocator)
	if err != nil {
		return bmap_err(.IO_Error, fmt.tprintf("read_entire_file %q: %v", path, err))
	}
	defer delete(data, doc.allocator)
	return bmap_load_from_bytes(doc, data)
}

bmap_load_from_bytes :: proc(doc: ^Map_DB_Document, data: []byte) -> BMAP_Result {
	if doc == nil {
		return bmap_err(.IO_Error, "nil doc")
	}
	// Decode into the document arena for the duration of the call, but
	// restore the caller's allocator on every exit path.
	old_allocator := context.allocator
	context.allocator = doc.allocator
	defer context.allocator = old_allocator

	if int(len(data)) < size_of(BMAP_Header) {
		return bmap_err(.Truncated, "data shorter than header")
	}
	hdr := cast(^BMAP_Header)raw_data(data)
	if hdr.magic != BMAP_MAGIC {
		return bmap_err(.Bad_Magic, fmt.tprintf("bad magic %v (expected %v)", hdr.magic, BMAP_MAGIC))
	}

	file_major := hdr.version >> 24
	file_minor := (hdr.version >> 16) & 0xFF
	file_patch := hdr.version & 0xFFFF
	if file_major != BMAP_VERSION_MAJOR {
		return bmap_err(.Unsupported_Version, fmt.tprintf(
			"major version mismatch: file %d.x, this build reads %d.x",
			file_major, BMAP_VERSION_MAJOR,
		))
	}
	if file_minor != BMAP_VERSION_MINOR || file_patch != BMAP_VERSION_PATCH {
		log.warnf("[bmap] file minor/patch %d.%d != build %d.%d; loading anyway",
			file_minor, file_patch, BMAP_VERSION_MINOR, BMAP_VERSION_PATCH)
	}

	if int(hdr.section_count) > 64 {
		return bmap_err(.Bad_Section, "section count too large")
	}

	// Body end from the declared spans. Payload bounds are checked after the
	// checksum so a corrupt trailer is reported before a truncated payload.
	body_end := int(size_of(BMAP_Header))
	for _ in 0 ..< int(hdr.section_count) {
		if body_end + size_of(BMAP_Section_Header) > len(data) {
			return bmap_err(.Truncated, "section table overruns file (pre-checksum)")
		}
		sh := cast(^BMAP_Section_Header)raw_data(data[body_end:])
		body_end += size_of(BMAP_Section_Header) + int(sh.length)
	}

	if (hdr.flags & BMAP_FLAG_HAS_CHECKSUM) != 0 {
		if body_end + 4 > len(data) {
			return bmap_err(.Truncated, "checksum trailer missing")
		}
		want := hash.crc32(data[size_of(BMAP_Header):body_end])
		got  := u32(data[body_end + 0])        |
		       (u32(data[body_end + 1]) <<  8) |
		       (u32(data[body_end + 2]) << 16) |
		       (u32(data[body_end + 3]) << 24)
		if want != got {
			return bmap_err(.Bad_Checksum, fmt.tprintf("crc32 mismatch: got 0x%08x, want 0x%08x", got, want))
		}
	}

	// Collect validated payload spans once; both decode passes reuse them.
	sections := make([dynamic]bmap_section, 0, int(hdr.section_count), doc.allocator)
	defer delete(sections)
	offset := int(size_of(BMAP_Header))
	for _ in 0 ..< int(hdr.section_count) {
		if offset + size_of(BMAP_Section_Header) > len(data) {
			return bmap_err(.Truncated, "section table overruns file")
		}
		sh := cast(^BMAP_Section_Header)raw_data(data[offset:])
		offset += size_of(BMAP_Section_Header)
		if offset + int(sh.length) > len(data) {
			return bmap_err(.Truncated, "section overruns file")
		}
		append(&sections, bmap_section{id = sh.id, payload = data[offset:offset + int(sh.length)]})
		offset += int(sh.length)
	}

	map_db_reset(doc)
	// String-table entries are decoded straight into the doc arena and then
	// borrowed by the document (metadata / assets / chunks / entities), so the
	// table itself is only the backing store. Freeing individual entries would
	// invalidate document strings; the arena reclaims them on release.
	strtab: [dynamic]string
	defer delete(strtab)
	strtab_index := make(map[string]u32, doc.allocator)
	defer delete(strtab_index)

	// STRINGS first: every other section resolves names through it.
	for s in sections {
		if s.id != BMAP_SECTION_STRINGS do continue
		if !bmap_decode_strings(s.payload, &strtab, doc.allocator) {
			return bmap_err(.Bad_String_Table, "string table decode failed")
		}
	}

	saw_metadata  := false
	saw_entities  := false
	saw_hierarchy := false
	for s in sections {
		switch s.id {
		case BMAP_SECTION_METADATA:
			if !bmap_decode_metadata(s.payload, doc, &strtab) {
				return bmap_err(.Bad_Section, "metadata decode failed")
			}
			saw_metadata = true
		case BMAP_SECTION_ASSETS:
			if !bmap_decode_assets(s.payload, doc, &strtab) {
				return bmap_err(.Bad_Section, "assets decode failed")
			}
		case BMAP_SECTION_CHUNKS:
			if !bmap_decode_chunks(s.payload, doc, &strtab) {
				return bmap_err(.Bad_Section, "chunks decode failed")
			}
		case BMAP_SECTION_ENTITIES:
			if !bmap_decode_entities(s.payload, doc, &strtab) {
				return bmap_err(.Bad_Section, "entities decode failed")
			}
			saw_entities = true
		case BMAP_SECTION_HIERARCHY:
			if !bmap_decode_hierarchy(s.payload, doc) {
				return bmap_err(.Bad_Section, "hierarchy decode failed")
			}
			saw_hierarchy = true
		case BMAP_SECTION_ENTITY_WORLD:
			if !bmap_decode_entity_world(s.payload, doc) {
				return bmap_err(.Bad_Section, "entity world decode failed")
			}
		case BMAP_SECTION_STRINGS:
		case:
			// Unknown sections are skipped for forward compatibility.
		}
	}

	if !saw_metadata {
		return bmap_err(.Missing_Required_Section, "METADATA section is required")
	}
	if saw_entities && !saw_hierarchy {
		return bmap_err(.Missing_Required_Section, "HIERARCHY section missing (required when ENTITIES present)")
	}

	clear(&doc.entity_by_index)
	map_db_rebuild_indices(doc)

	// On-disk Asset_IDs are file-local; re-intern them into the Core database so
	// runtime refs are session-stable.
	map_db_remap_asset_ids(doc)

	return {}
}

@(private)
bmap_string_table_build :: proc(
	doc: ^Map_DB_Document,
	strtab: ^[dynamic]string,
	index: ^map[string]u32,
) {
	// Reserved slot 0 = "" (empty / null).
	append(strtab, "")

	add :: proc(s: string, strtab: ^[dynamic]string, index: ^map[string]u32) {
		if len(s) == 0 do return
		if _, ok := index^[s]; ok do return
		index^[s] = u32(len(strtab^))
		append(strtab, s)
	}

	add(doc.metadata.name, strtab, index)
	add(doc.metadata.source_path, strtab, index)
	add(doc.metadata.source_format, strtab, index)
	add(doc.metadata.generator, strtab, index)
	add(doc.metadata.generator_version, strtab, index)

	for a in doc.assets {
		add(a.source, strtab, index)
		add(a.name,   strtab, index)
	}
	for c in doc.chunks {
		add(c.name, strtab, index)
	}
	for e in doc.entities {
		add(e.name, strtab, index)
		if e.has_render_model {
			add(e.render_model.model_source, strtab, index)
			for m in e.render_model.materials {
				add(m, strtab, index)
			}
		}
		for t in e.tags {
			add(t, strtab, index)
		}
	}
}

@(private)
str_index_for :: proc(s: string, index: ^map[string]u32) -> u32 {
	if len(s) == 0 do return 0
	if index == nil do return 0
	if v, ok := index^[s]; ok do return v
	return 0
}

@(private)
str_lookup :: proc(strtab: ^[dynamic]string, ix: u32) -> string {
	if strtab == nil do return ""
	if int(ix) >= len(strtab^) do return ""
	return strtab^[ix]
}

@(private)
bmap_encode_metadata :: proc(
	doc: ^Map_DB_Document,
	index: ^map[string]u32,
	buf: ^[dynamic]u8,
) {
	w_u32(buf, str_index_for(doc.metadata.name,               index))
	w_u32(buf, str_index_for(doc.metadata.source_format,     index))
	w_u32(buf, str_index_for(doc.metadata.source_path,       index))
	w_u32(buf, str_index_for(doc.metadata.generator,         index))
	w_u32(buf, str_index_for(doc.metadata.generator_version, index))
	w_i64(buf, doc.metadata.created_at_unix)
	w_u8 (buf, bitset_u8(doc.metadata.flags))
	w_f32(buf, doc.metadata.chunk_size)
}

@(private)
bmap_encode_strings :: proc(strings_slice: []string, buf: ^[dynamic]u8) {
	w_u32(buf, u32(len(strings_slice)))
	for s in strings_slice {
		w_u32(buf, u32(len(s)))
		raw := transmute([]u8)s
		append_elems(buf, ..raw)
	}
}

@(private)
bmap_encode_assets :: proc(doc: ^Map_DB_Document, index: ^map[string]u32, buf: ^[dynamic]u8) {
	w_u32(buf, u32(len(doc.assets)))
	for a in doc.assets {
		w_u32(buf, u32(a.id))
		w_u8 (buf, u8(a.type))
		w_u32(buf, str_index_for(a.source, index))
		w_u32(buf, str_index_for(a.name,   index))
	}
}

@(private)
bmap_encode_chunks :: proc(doc: ^Map_DB_Document, index: ^map[string]u32, buf: ^[dynamic]u8) {
	w_u32(buf, u32(len(doc.chunks)))
	for c in doc.chunks {
		w_u64(buf, u64(c.id))
		w_u32(buf, str_index_for(c.name, index))
		w_aabb(buf, c.bounds)
		w_u8 (buf, bitset_u8(c.flags))
		w_u32(buf, u32(len(c.entities)))
		for ei in c.entities {
			w_u32(buf, ei)
		}
	}
}

@(private)
bmap_encode_entities :: proc(doc: ^Map_DB_Document, index: ^map[string]u32, buf: ^[dynamic]u8) {
	w_u32(buf, u32(len(doc.entities)))
	for e in doc.entities {
		w_u32(buf, e.entity_index)
		w_u8 (buf, u8(e.kind))
		w_u32(buf, str_index_for(e.name, index))
		w_u8 (buf, e.has_transform ? 1 : 0)
		if e.has_transform {
			w_vec3(buf, e.transform.position)
			w_quat_xyzw(buf, e.transform.rotation)
			w_vec3(buf, e.transform.scale)
		}
		w_u8 (buf, e.has_render_model ? 1 : 0)
		if e.has_render_model {
			w_u32(buf, str_index_for(e.render_model.model_source, index))
			w_u8 (buf, bitset_u8(e.render_model.flags))
			w_u32(buf, u32(len(e.render_model.materials)))
			for m in e.render_model.materials {
				w_u32(buf, str_index_for(m, index))
			}
		}
		w_u8 (buf, e.has_chunk ? 1 : 0)
		if e.has_chunk do w_u64(buf, u64(e.chunk))
		w_u8 (buf, e.has_bounds ? 1 : 0)
		if e.has_bounds {
			w_aabb(buf, e.bounds.local)
			w_aabb(buf, e.bounds.world)
		}
		w_u8 (buf, e.has_spatial_state ? 1 : 0)
		if e.has_spatial_state do w_u8(buf, bitset_u8(e.spatial_state.flags))
		w_u32(buf, u32(len(e.asset_refs)))
		for ar in e.asset_refs {
			w_u32(buf, u32(ar.slot))
			w_u32(buf, u32(ar.asset_id))
		}
		w_u32(buf, u32(len(e.tags)))
		for t in e.tags {
			w_u32(buf, str_index_for(t, index))
		}
	}
}

@(private)
bmap_encode_hierarchy :: proc(doc: ^Map_DB_Document, buf: ^[dynamic]u8) {
	parent      := make([]i32, len(doc.entities), context.allocator)
	first_child := make([]i32, len(doc.entities), context.allocator)
	next_sibling:= make([]i32, len(doc.entities), context.allocator)
	defer {
		delete(parent)
		delete(first_child)
		delete(next_sibling)
	}
	for &p in first_child do p = -1
	for &n in next_sibling do n = -1

	for e, i in doc.entities {
		parent[i] = (e.parent >= 0 && e.parent < len(doc.entities)) ? i32(e.parent) : -1
	}

	for _, i in doc.entities {
		if parent[i] < 0 do continue
		next_sibling[i] = first_child[parent[i]]
		first_child[parent[i]] = i32(i)
	}

	w_u32(buf, u32(len(doc.entities)))
	for i in 0 ..< len(doc.entities) {
		w_i32(buf, parent[i])
		w_i32(buf, first_child[i])
		w_i32(buf, next_sibling[i])
	}
}

@(private)
bmap_encode_entity_world :: proc(doc: ^Map_DB_Document, buf: ^[dynamic]u8) {
	w_u32(buf, u32(len(doc.entities)))
	for e in doc.entities {
		m := e.has_world ? e.world : mth.MAT4_IDENTITY
		for v in m do w_f32(buf, v)
	}
}

@(private)
bmap_decode_strings :: proc(payload: []byte, strtab: ^[dynamic]string, allocator: runtime.Allocator) -> bool {
	r := &Reader{data = payload}
	count: u32
	if !r_u32(r, &count) do return false
	for _ in 0 ..< int(count) {
		s, ok := r_str(r, allocator)
		if !ok do return false
		append(strtab, s)
	}
	return true
}

// Free every cloned string; the strtab itself is freed by the caller.


@(private)
bmap_decode_metadata :: proc(
	payload: []byte,
	doc: ^Map_DB_Document,
	strtab: ^[dynamic]string,
) -> bool {
	r := &Reader{data = payload}
	name_ix: u32
	src_fmt_ix: u32
	src_path_ix: u32
	gen_ix: u32
	gen_ver_ix: u32
	created_at: i64
	flags_u8: u8
	chunk_size: f32
	if !r_u32(r, &name_ix)     do return false
	if !r_u32(r, &src_fmt_ix)  do return false
	if !r_u32(r, &src_path_ix) do return false
	if !r_u32(r, &gen_ix)      do return false
	if !r_u32(r, &gen_ver_ix)  do return false
	if !r_i64(r, &created_at)  do return false
	if !r_u8 (r, &flags_u8)    do return false
	if !r_f32(r, &chunk_size)  do return false
	doc.metadata.name               = str_lookup(strtab, name_ix)
	doc.metadata.source_format     = str_lookup(strtab, src_fmt_ix)
	doc.metadata.source_path       = str_lookup(strtab, src_path_ix)
	doc.metadata.generator         = str_lookup(strtab, gen_ix)
	doc.metadata.generator_version = str_lookup(strtab, gen_ver_ix)
	doc.metadata.created_at_unix   = created_at
	doc.metadata.flags             = u8_to_bitset(flags_u8, ECS.Map_Flags)
	doc.metadata.chunk_size        = chunk_size
	return true
}

@(private)
bmap_decode_assets :: proc(
	payload: []byte,
	doc: ^Map_DB_Document,
	strtab: ^[dynamic]string,
) -> bool {
	r := &Reader{data = payload}
	count: u32
	if !r_u32(r, &count) do return false
	for _ in 0 ..< int(count) {
		id: u32
		t:  u8
		src_ix: u32
		name_ix: u32
		if !r_u32(r, &id)      do return false
		if !r_u8 (r, &t)       do return false
		if !r_u32(r, &src_ix)  do return false
		if !r_u32(r, &name_ix) do return false
		append(&doc.assets, Map_Asset_Entry {
			id     = ECS.Asset_ID(id),
			type   = transmute(Core.Asset_Type)t,
			source = str_lookup(strtab, src_ix),
			name   = str_lookup(strtab, name_ix),
		})
	}
	return true
}

@(private)
bmap_decode_chunks :: proc(
	payload: []byte,
	doc: ^Map_DB_Document,
	strtab: ^[dynamic]string,
) -> bool {
	r := &Reader{data = payload}
	count: u32
	if !r_u32(r, &count) do return false
	for _ in 0 ..< int(count) {
		id_raw: u64
		name_ix: u32
		flags_u8: u8
		ec: u32
		if !r_u64(r, &id_raw) || !r_u32(r, &name_ix) do return false
		c := Map_Chunk {
			id   = ECS.Chunk_ID(id_raw),
			name = str_lookup(strtab, name_ix),
		}
		if !r_aabb(r, &c.bounds) do return false
		if !r_u8(r, &flags_u8) || !r_u32(r, &ec) do return false
		c.flags = u8_to_bitset(flags_u8, ECS.Chunk_Flags)
		for _ in 0 ..< int(ec) {
			ei: u32
			if !r_u32(r, &ei) do return false
			append(&c.entities, ei)
		}
		append(&doc.chunks, c)
	}
	return true
}

@(private)
bmap_decode_entities :: proc(
	payload: []byte,
	doc: ^Map_DB_Document,
	strtab: ^[dynamic]string,
) -> bool {
	r := &Reader{data = payload}
	count: u32
	if !r_u32(r, &count) do return false
	for _ in 0 ..< int(count) {
		e: Map_Entity
		e_ix: u32
		kind: u8
		name_ix: u32
		if !r_u32(r, &e_ix) || !r_u8(r, &kind) || !r_u32(r, &name_ix) do return false
		e.entity_index = e_ix
		e.kind         = transmute(Map_Entity_Kind)kind
		e.name         = str_lookup(strtab, name_ix)

		has_t: u8
		if !r_u8(r, &has_t) do return false
		if has_t != 0 {
			e.has_transform = true
			if !r_vec3(r, &e.transform.position) ||
			   !r_quat_xyzw(r, &e.transform.rotation) ||
			   !r_vec3(r, &e.transform.scale) {
				return false
			}
		}
		has_rm: u8
		if !r_u8(r, &has_rm) do return false
		if has_rm != 0 {
			e.has_render_model = true
			ms_ix: u32
			flags_u8: u8
			matc: u32
			if !r_u32(r, &ms_ix) || !r_u8(r, &flags_u8) || !r_u32(r, &matc) do return false
			e.render_model.model_source = str_lookup(strtab, ms_ix)
			e.render_model.flags        = u8_to_bitset(flags_u8, ECS.Render_Instance_Flags)
			for _ in 0 ..< int(matc) {
				m_ix: u32
				if !r_u32(r, &m_ix) do return false
				append(&e.render_model.materials, str_lookup(strtab, m_ix))
			}
		}
		has_c: u8
		if !r_u8(r, &has_c) do return false
		if has_c != 0 {
			e.has_chunk = true
			c_raw: u64
			if !r_u64(r, &c_raw) do return false
			e.chunk = ECS.Chunk_ID(c_raw)
		}
		has_b: u8
		if !r_u8(r, &has_b) do return false
		if has_b != 0 {
			e.has_bounds = true
			if !r_aabb(r, &e.bounds.local) || !r_aabb(r, &e.bounds.world) do return false
		}
		has_s: u8
		if !r_u8(r, &has_s) do return false
		if has_s != 0 {
			e.has_spatial_state = true
			flags_u8: u8
			if !r_u8(r, &flags_u8) do return false
			e.spatial_state.flags = u8_to_bitset(flags_u8, ECS.Spatial_Flags)
		}
		arc: u32
		if !r_u32(r, &arc) do return false
		for _ in 0 ..< int(arc) {
			slot: u32
			aid:  u32
			if !r_u32(r, &slot) || !r_u32(r, &aid) do return false
			append(&e.asset_refs, Map_Asset_Ref {
				slot     = u16(slot),
				asset_id = ECS.Asset_ID(aid),
			})
		}
		tagc: u32
		if !r_u32(r, &tagc) do return false
		for _ in 0 ..< int(tagc) {
			t_ix: u32
			if !r_u32(r, &t_ix) do return false
			append(&e.tags, str_lookup(strtab, t_ix))
		}
		append(&doc.entities, e)
	}
	return true
}

@(private)
bmap_decode_hierarchy :: proc(payload: []byte, doc: ^Map_DB_Document) -> bool {
	r := &Reader{data = payload}
	count: u32
	if !r_u32(r, &count) do return false
	if int(count) != len(doc.entities) do return false

	parents      := make([]i32, count, context.allocator)
	first_child  := make([]i32, count, context.allocator)
	next_sibling := make([]i32, count, context.allocator)
	defer {
		delete(parents)
		delete(first_child)
		delete(next_sibling)
	}

	for i in 0 ..< int(count) {
		if !r_i32(r, &parents[i])      do return false
		if !r_i32(r, &first_child[i])  do return false
		if !r_i32(r, &next_sibling[i]) do return false
	}

	for i in 0 ..< int(count) {
		doc.entities[i].parent = int(parents[i])
	}
	for slot in 0 ..< int(count) {
		child := first_child[slot]
		for child >= 0 {
			append(&doc.entities[slot].children, int(child))
			child = next_sibling[child]
		}
	}
	return true
}

@(private)
bmap_decode_entity_world :: proc(payload: []byte, doc: ^Map_DB_Document) -> bool {
	r := &Reader{data = payload}
	count: u32
	if !r_u32(r, &count) do return false
	if int(count) != len(doc.entities) do return false

	for i in 0 ..< int(count) {
		m: mth.Mat4
		for &v in m {
			if !r_f32(r, &v) do return false
		}
		doc.entities[i].world = m
		doc.entities[i].has_world = true
	}
	return true
}

// Restore a bit_set from its low byte.
@(private)
u8_to_bitset :: proc(b: u8, $T: typeid) -> T {
	out: T
	(cast(^u8)&out)^ = b
	return out
}
