// Engine/src/Modules/BF_MapDB/Mod.odin
//
// BF_MapDB module entry point. Owns the pipeline
// Blender/Anvil -> GLTF/GLB -> Map_DB_Document (.bmap) -> ECS chunk streaming.
// Registers "BF_MapDB.Service" and the "BF_MapDB.StreamChunks" .PreUpdate DAG
// system.

package BF_MapDB

import "core:log"
import "../../Core"

// === MODULE_IDENTITY (parsed by rbs) ===
IDENTITY :: Core.Lib_Descriptor {
	api_version    = Core.LIB_API_VERSION,
	name           = "BF_MapDB",
	version        = Core.Version{0, 0, 1},
	author         = "armscream",
	description    = "GLTF/GLB import, persistent Map DB conversion, versioned .bmap serialization, ECS chunk streaming.",
	component_kind = .Module,
	type           = .Other,
	flags          = {.Runtime, .Provides_Service},
	capabilities   = {.Custom},
	dependencies   = {
		{
			name            = "BF_ECS",
			min_version     = Core.Version{0, 0, 1},
			max_version     = Core.Version{9, 9, 9},
			has_max_version = true,
			has_min_version = true,
			optional        = false,
		},
	},
	dependency_count = 1,
}
// === END MODULE_IDENTITY ===

MODULE_API := Core.LIB_API {
	descriptor = IDENTITY,
	load       = module_load,
	register   = module_register,
	activate   = module_activate,
	deactivate = module_deactivate,
	unload     = module_unload,
}

when #config(BUILDING_BF_MAPDB_DLL, false) {
	@(export)
	bifrost_lib_get_api :: proc() -> ^Core.LIB_API {
		return &MODULE_API
	}
}

// Engine-owned settings pointer, resolved through lib_context_query. Core
// package globals are per-DLL zero copies, so Service.odin must never call
// Core.project_settings_get() from inside the DLL.
@(private)
MAPDB_PROJECT_SETTINGS: ^Core.Project_Settings

// Engine-owned service registry. Core.engine_get_ecs_world() reads the DLL's
// zero-valued GLOBAL_SERVICE_REGISTRY, so MapDB resolves BF_ECS.World here.
@(private)
MAPDB_SERVICE_REGISTRY: ^Core.Service_Registry

mapdb_set_project_settings :: proc(settings: ^Core.Project_Settings) {
	MAPDB_PROJECT_SETTINGS = settings
}

mapdb_project_settings :: proc() -> ^Core.Project_Settings {
	return MAPDB_PROJECT_SETTINGS
}

mapdb_service_registry :: proc() -> ^Core.Service_Registry {
	return MAPDB_SERVICE_REGISTRY
}

@(private)
service_registry_from_lib :: proc(ctx: ^Core.Lib_Context) -> ^Core.Service_Registry {
	if ctx == nil do return nil
	raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_SERVICE_REGISTRY,
		Core.SERVICE_REGISTRY_API_VERSION,
	)
	if raw == nil do return nil
	return cast(^Core.Service_Registry)raw
}

// Resolves the engine-owned ECS World service; nil when BF_ECS is absent or
// not yet active.
mapdb_ecs_world :: proc() -> rawptr {
	reg := MAPDB_SERVICE_REGISTRY
	if reg == nil do return nil
	handle, found := Core.service_find(reg, "BF_ECS.World")
	if !found do return nil
	return Core.service_get(reg, handle)
}

module_load :: proc(ctx: ^Core.Lib_Context) -> bool {
	context.logger = log.create_console_logger()
	mapdb_set_project_settings(Core.project_settings_from_lib(ctx))
	log.info("[MapDB] loaded")
	return true
}

module_register :: proc(ctx: ^Core.Lib_Context) -> bool {
	// Cache the engine-owned settings, registry and asset database before
	// anything reads chunk_size or resolves BF_ECS.World.
	mapdb_set_project_settings(Core.project_settings_from_lib(ctx))
	MAPDB_SERVICE_REGISTRY = service_registry_from_lib(ctx)

	if raw := Core.lib_context_query(
		ctx,
		Core.CORE_LIB_INTERFACE_ASSET_DB,
		Core.ASSET_DB_API_VERSION,
	); raw != nil {
		mapdb_set_asset_db(cast(^Core.Asset_DB)raw)
	}
	if !register_mapdb_service(ctx) {
		log.info("[MapDB] module_register: service registration skipped")
	} else {
		log.info("[MapDB] module_register: service registered")
	}
	return true
}

module_activate :: proc(ctx: ^Core.Lib_Context) -> bool {
	if !register_mapdb_systems(ctx) {
		log.warn("[MapDB] system registration skipped")
	}
	log.info("[MapDB] active")
	return true
}

module_deactivate :: proc(ctx: ^Core.Lib_Context) {
	_ = ctx
	if r, ok := mapdb_runtime(); ok && r != nil && r.has_map {
		mapdb_release()
	}
}

module_unload :: proc(ctx: ^Core.Lib_Context) {
	_ = ctx
	log.info("[MapDB] unloaded")
}
