// Engine/src/Modules/BF_MapDB/Asset_Remap.odin
//
// Runtime asset-identity remap.
//
// `.bmap` persists file-local Asset_IDs so a document is self-contained. At
// runtime every source is interned into the Core asset database, the document's
// asset table is rewritten to the session-stable ids, and renderable assets are
// queued for the loader. BF_MapDB keeps no registry of its own:
// map_db_find_asset resolves by source, so a chunk streamed after this remap
// picks up the new ids.

package BF_MapDB

import "core:log"
import Core "../../Core"
import ECS "../BF_ECS"

MAPDB_ASSET_DB: ^Core.Asset_DB

mapdb_set_asset_db :: proc(db: ^Core.Asset_DB) {
	MAPDB_ASSET_DB = db
}

// Registers `source` and, when the Core database is attached, rewrites the
// entry to the session id and queues the payload. Placement uses it so a fresh
// entity streams with a resolvable model.
map_db_intern_asset :: proc(
	doc: ^Map_DB_Document,
	source: string,
	type: Core.Asset_Type,
	name: string,
) -> ECS.Asset_ID {
	if doc == nil || len(source) == 0 do return Core.ASSET_INVALID
	id := map_db_register_asset(doc, source, type, name)

	db := MAPDB_ASSET_DB
	if !Core.asset_db_is_valid(db) do return id
	session := Core.asset_intern(db, type, source)
	if session == Core.ASSET_INVALID do return id

	for &asset in doc.assets {
		if asset.source == source && asset.type == type do asset.id = session
	}
	if doc.asset_by_key != nil {
		doc.asset_by_key[Map_Asset_Key{source = source, type = type}] = session
	}
	#partial switch type {
	case .Model, .Material, .Texture:
		Core.asset_request(db, session)
	case:
	}
	return id
}

// Rewrites doc.assets[].id from file-local ids to Core asset ids and requests
// every renderable asset. With no database attached (offline tools) the
// document keeps its baked ids.
map_db_remap_asset_ids :: proc(doc: ^Map_DB_Document) -> int {
	if doc == nil do return 0
	db := MAPDB_ASSET_DB
	if !Core.asset_db_is_valid(db) {
		log.warn("[mapdb] asset database unavailable; keeping baked asset ids")
		return 0
	}

	remapped := 0
	for &asset in doc.assets {
		if len(asset.source) == 0 do continue
		id := Core.asset_intern(db, asset.type, asset.source)
		if id == Core.ASSET_INVALID {
			log.warnf("[mapdb] unsafe or empty asset source %q; keeping baked id", asset.source)
			continue
		}
		if id != asset.id {
			asset.id = id
			remapped += 1
		}
		#partial switch asset.type {
		case .Model, .Material, .Texture:
			Core.asset_request(db, id)
		case:
		}
	}
	if remapped > 0 {
		log.infof("[mapdb] remapped %d asset id(s) into the Core asset database", remapped)
	} else {
		log.infof("[mapdb] asset ids already match the Core database (%d assets)", len(doc.assets))
	}
	// The asset index holds the pre-remap ids.
	map_db_rebuild_asset_index(doc)
	return remapped
}
