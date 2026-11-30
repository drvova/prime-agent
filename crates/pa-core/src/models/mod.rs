//! Model subsystem: resolver and Prime Inference private models.

pub use allowlist::{
    assert_model_allowed, load_model_allowlist, model_allowed, ModelAllowlist,
    ModelAllowlistRefusal,
};
pub use registry::{
    ModelRegistry, ProviderRequestConfig, QuotaFallback, ResolvedRequestAuth,
    SetModelSelectionError,
};

pub use catalog_view::CatalogRefresh;

pub use catalog_chain::{
    catalog_for, install_catalog, prime_credentials_for_dir, spawn_hourly_refresh, startup_refresh,
};
/// The refresh triggers (`pa-models`' own enum — the daemon's picker-open
/// and auth-change wiring selects it; pa-daemon's runtime surface goes
/// through pa-core, so the trigger rides this re-export).
pub use pa_models::RefreshTrigger;

pub mod allowlist;
pub(crate) mod catalog_chain;
pub(crate) mod catalog_view;
pub(crate) mod custom;
pub mod image_model_routing;
pub(crate) mod learned_window;
pub(crate) mod prime_inference;
pub(crate) mod registry;
pub(crate) mod resolver;
pub(crate) mod session_restore;
pub(crate) mod startup_fallback;

pub use custom::{
    apply_model_override, load_custom_models, merge_compat, parse_models_config,
    strip_json_comments, validate_config, CustomModelsResult, ModelOverride, ModelsConfig,
    ProviderOverride,
};
pub use image_model_routing::{
    resolve_image_model_override, ImageModelRoutingInputs, ResolvedImageModel,
};
pub use prime_inference::{
    is_private_prime_inference_model, is_private_prime_inference_model_id,
    private_prime_inference_models, PRIME_INFERENCE_BASE_URL,
};
pub use resolver::{
    build_fallback_model, find_exact_model_reference_match, find_initial_model,
    find_preferred_default_model, pick_bare_model_id, resolve_cli_model,
    resolve_model_scope_from_models, scope_patterns_select_reference, InitialModelOptions,
    ResolveCliModelResult, ScopedModel, PRIME_INFERENCE_DEFAULT_MODEL_ID,
};
pub use session_restore::{
    find_session_model_with_readiness_wait, resolve_model_scope_from_models_with_readiness,
    SESSION_MODEL_RESTORE_READINESS_TIMEOUT_MS,
};
pub use startup_fallback::{
    default_model_fallback_message, restore_fallback_message, startup_chain_model,
};
