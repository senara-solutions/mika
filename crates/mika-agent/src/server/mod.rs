mod a2a;
pub mod a2a_wait_queue;
mod auth;
pub mod budget_guard;
pub mod check_suite_dedup;
pub mod checkpoint;
pub mod ci_failure_handler;
pub mod ci_success_handler;
pub(crate) mod comment_triage;
pub mod compact;
pub mod dashboard;
pub mod dashboard_dev_runs;
pub mod deadline_verdict;
pub mod draft_pr_opened_handler;
pub mod embedded_dashboard;
pub mod fabrication_p0_guard;
mod handlers;
pub mod investigate;
pub mod iterate_dispatch;
pub mod json_extractor;
pub mod merge_ready_handler;
// Privé comme `milestone_context_handler`, et pour la même raison : un injecteur
// à effet de bord seul n'a qu'un appelant, `handlers`, qui est son frère sous
// `server` et voit donc les items privés de leur parent commun (mika#3022).
mod merged_pr_ready_cleanup_handler;
mod milestone_context_handler;
pub mod openapi;
pub mod permissions_stream;
pub mod ready_label_handler;
pub mod rewind;
pub mod sessions;
pub(crate) mod sse_shutdown;
pub mod state;
pub mod sync_debounce;
pub mod tasks_stream;
pub mod team_runs;
pub mod tier_guard;
pub mod types;
pub mod upstream_close_handler;
pub mod variants;
pub(crate) mod verdict;
pub mod verdict_handler;
pub(crate) mod webhook_prefilter;
pub mod webhook_queue;
pub mod webhook_queue_v2;
pub(crate) mod webhook_turn_outcome;

use crate::kg::config::KgAgentConfig;
use anyhow::{Context as _, Result, anyhow};
use axum::{
    Router,
    extract::Request,
    http, middleware,
    response::Response,
    routing::{get, post},
};
use secrecy::ExposeSecret;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;
use tower_http::cors::CorsLayer;
use tower_http::limit::RequestBodyLimitLayer;
use tower_http::trace::TraceLayer;
use tracing::{debug, error, info, warn};

/// Carries HTTP method and path from request to response extensions,
/// making them available to TraceLayer's `on_response` callback as
/// top-level JSON fields (not nested inside the `spans` array).
#[derive(Clone, Debug)]
struct RequestMeta {
    method: String,
    path: String,
}

/// Middleware that captures method and path from the request and injects
/// them into response extensions for downstream logging.
async fn inject_request_meta(request: Request, next: middleware::Next) -> Response {
    let meta = RequestMeta {
        method: request.method().to_string(),
        path: request.uri().path().to_owned(),
    };
    let mut response = next.run(request).await;
    response.extensions_mut().insert(meta);
    response
}

use mika_common::agent;
use mika_common::config::Settings;
use mika_common::embedding::EmbeddingClient;
use mika_common::home;

use crate::async_db::AsyncDatabase;
use crate::db::Database;
use crate::messaging::{GatewayMessageSender, MessageSender};
use crate::startup;
use crate::task_engine::{self, TaskDispatcher, TaskEngine};
use crate::tools;

use state::{AgentState, AppState};

/// Cron schedule for the heartbeat recurring task: every hour on the hour.
/// Pre-filters (active hours, rate limits, recent activity) are applied at dispatch time.
const HEARTBEAT_CRON: &str = "0 0 * * * *";

/// Cron schedule for the auto-pull check: every 10 minutes (mika#1363).
/// Pre-filters (groomed-not-ready, priority ordering, queue-empty gate) applied at dispatch time.
const AUTO_PULL_CRON: &str = "0 */10 * * * *";

/// Default cron schedule for the curator review: daily at 03:00 UTC (mika#1584).
const CURATOR_REVIEW_CRON: &str = "0 0 3 * * *";

/// Cron schedule for the wip-rescue auto-resume scan: every 5 minutes (mika#1852).
/// Low-priority (fond-de-file, AC7); the scan handles at most one draft per tick
/// (concurrency cap = 1, AC6).
const WIP_RESCUE_CRON: &str = "0 */5 * * * *";

/// Cron schedule for the QA-review reconciliation scan: every 15 minutes
/// (mika#2334). Fond-de-file like `wip_rescue`; the per-tick cap
/// (`MIKA_QA_REVIEW_RECONCILE_MAX_PER_TICK`, default 3) is what spreads the
/// one-off backlog the first tick after deployment sees.
const QA_REVIEW_RECONCILE_CRON: &str = "0 */15 * * * *";

/// Cron du reaper de worktrees de PR terminale : toutes les dix minutes
/// (mika#2420).
///
/// Aligné sur [`AUTO_PULL_CRON`], et cette cadence est ce qui rend le hook
/// post-merge superflu : le disque monte d'environ 8 %/h sur la machine mesurée,
/// donc dix minutes de latence coûtent ~1,3 % de disque — négligeable devant
/// l'écart entre 55 % et 85 % que la purge manuelle refait trois fois par jour.
const WORKTREE_REAP_CRON: &str = "0 */10 * * * *";

/// Seuil de l'avertissement de taille de `mika.db` (mika#2658).
///
/// **Dérivation.** 1 012 Mo mesurés le 2026-10-03 − ≈ 475 Mo de payload
/// `embedding_json` récupérés par la migration v56 ≈ 540 Mo de plancher, dont
/// ≈ 240 Mo sont les fenêtres de 30 jours de `tool_calls` + `llm_calls`
/// (`task_engine/engine.rs`, étape 5 de `startup_recovery`). × 1,5 ≈ 800 Mo.
///
/// **Pourquoi il bouge.** Le 500 Mo d'origine était franchi *en permanence* :
/// un seuil qu'on ne repasse jamais sous n'alerte sur rien.
///
/// **La dérivation est à recalculer, et mika#2735 dit pourquoi.** Les ≈ 475 Mo
/// ne sont rendus au système que par un compactage, et il n'y en a plus aucun
/// dans le chemin de démarrage depuis mika#2735 — la migration v56 ne fait plus
/// que rendre les pages à la *freelist*. La ligne `v56: vacuum complete` qui
/// devait donner le plancher mesuré n'existe plus. Donc ce seuil est franchi
/// *en permanence* lui aussi, jusqu'au premier compactage opérateur (runbook :
/// `docs/deployment.md` § 4b *Schema Migrations and File Rewrites*).
/// Le plancher à comparer à 540 Mo est la taille **après** ce geste ; s'il s'en
/// écarte de plus de 20 %, corriger ce nombre ici — la dérivation est écrite
/// pour qu'il soit recalculable, pas pour qu'il soit cru.
const DB_SIZE_WARN_BYTES: u64 = 800_000_000;

/// Build the Axum router with all routes and middleware.
///
/// Shared between production `run_server` and test `test_app`.
fn build_router(state: AppState) -> Router {
    // CORS — scoped to dashboard routes only (GET + POST + OPTIONS)
    let cors_origin =
        std::env::var("MIKA_CORS_ORIGIN").unwrap_or_else(|_| "http://localhost:5173".to_string());
    let cors = CorsLayer::new()
        .allow_origin(
            cors_origin
                .parse::<http::HeaderValue>()
                .expect("MIKA_CORS_ORIGIN must be a valid header value"),
        )
        .allow_methods([http::Method::GET, http::Method::OPTIONS, http::Method::POST])
        .allow_headers([http::header::AUTHORIZATION, http::header::CONTENT_TYPE]);

    // Dashboard API routes (read-only, accepts dashboard OR internal token)
    let dashboard_routes = Router::new()
        .route("/timeline", get(dashboard::handle_timeline))
        .route(
            "/timeline/trace/{trace_id}",
            get(dashboard::handle_trace_detail),
        )
        .route(
            "/timeline/trace/{trace_id}/messages",
            get(dashboard::handle_trace_messages),
        )
        .route("/agents", get(dashboard::handle_agents_list))
        .route("/agents/{id}", get(dashboard::handle_agent_detail))
        .route(
            "/agents/{id}/sessions",
            get(dashboard::handle_agent_sessions),
        )
        .route("/agents/{id}/audit", get(dashboard::handle_agent_audit))
        .route("/agents/{id}/facts", get(dashboard::handle_agent_facts))
        // mika#2457 — the budget and model this agent is running under, with
        // the provenance of each half. Serves the record frozen at `init_agent`;
        // never re-reads the disk.
        .route("/agents/{id}/budget", get(dashboard::handle_agent_budget))
        .route("/sessions", get(dashboard::handle_sessions_list))
        .route("/sessions/{id}", get(dashboard::handle_session_detail))
        .route(
            "/sessions/{id}/messages",
            get(dashboard::handle_session_messages),
        )
        .route("/tasks", get(dashboard::handle_tasks_list))
        // mika#2360 — read-only recurring registry, metadata only, proxied
        // by the gateway's `/admin/tenants/{id}/recurring-tasks`.
        .route(
            "/recurring-tasks",
            get(dashboard::handle_recurring_registry),
        )
        .route("/tasks/{task_id}", get(dashboard::handle_task_detail))
        .route(
            "/tasks/{task_id}/children",
            get(dashboard::handle_task_children),
        )
        .route(
            "/tasks/{task_id}/descendants",
            get(dashboard::handle_task_descendants),
        )
        .route(
            "/tasks/{task_id}/sessions",
            get(dashboard::handle_task_sessions),
        )
        .route("/team-runs", get(dashboard::handle_team_runs_list))
        .route(
            "/team-runs/{run_id}",
            get(dashboard::handle_team_run_detail),
        )
        .route(
            "/team-runs/{run_id}/workspace",
            get(dashboard::handle_team_workspace),
        )
        .route(
            "/team-runs/{run_id}/summary",
            get(dashboard::handle_team_run_summary),
        )
        // Observability: LLM calls and tool calls
        .route("/llm-calls", get(dashboard::handle_llm_calls))
        .route("/llm-calls/cost-trend", get(dashboard::handle_cost_trend))
        .route("/llm-calls/{id}", get(dashboard::handle_llm_call_detail))
        .route(
            "/llm-calls/{id}/tool-calls",
            get(dashboard::handle_llm_call_tool_calls),
        )
        .route("/tool-calls", get(dashboard::handle_tool_calls))
        .route("/tool-calls/{id}", get(dashboard::handle_tool_call_detail))
        .route(
            "/traces/{trace_id}/llm-calls",
            get(dashboard::handle_trace_llm_calls),
        )
        .route(
            "/traces/{trace_id}/tool-calls",
            get(dashboard::handle_trace_tool_calls),
        )
        .route(
            "/sessions/{id}/llm-calls",
            get(dashboard::handle_session_llm_calls),
        )
        .route(
            "/sessions/{id}/tool-calls",
            get(dashboard::handle_session_tool_calls),
        )
        .route(
            "/sessions/{id}/skills",
            get(dashboard::handle_session_skills),
        )
        // Skills listing with optional property filters (mika#606)
        .route("/skills", get(dashboard::handle_skills_list))
        // Skill lifecycle management (mika#1582) — operator-tier
        .route(
            "/skills/{name}/promote",
            post(handlers::handle_skill_promote),
        )
        .route(
            "/skills/{name}/archive",
            post(handlers::handle_skill_archive),
        )
        .route("/dev-runs", get(dashboard_dev_runs::handle_dev_runs_list))
        .route(
            "/dev-runs/{task_id}",
            get(dashboard_dev_runs::handle_dev_run_detail),
        )
        // GitHub proxy endpoints for dashboard (issue/PR details)
        .route(
            "/github/issues/{owner}/{repo}/{number}",
            get(dashboard_dev_runs::handle_github_issue),
        )
        .route(
            "/github/pulls/{owner}/{repo}/{number}",
            get(dashboard_dev_runs::handle_github_pull),
        )
        .route(
            "/investigate",
            post(investigate::handle_investigate).layer(RequestBodyLimitLayer::new(
                investigate::INVESTIGATE_BODY_LIMIT,
            )),
        )
        // Dashboard toggle endpoints
        .route("/dashboard/enable", post(embedded_dashboard::handle_enable))
        .route(
            "/dashboard/disable",
            post(embedded_dashboard::handle_disable),
        )
        .route("/dashboard/status", get(embedded_dashboard::handle_status))
        // Variant management endpoints (read-only)
        .route("/skills/variants", get(variants::handle_variants_summary))
        .route(
            "/skills/{skill}/variants",
            get(variants::handle_skill_variants),
        )
        // Static route MUST come before {provider}/{model} wildcard
        .route(
            "/skills/{skill}/variants/reflect",
            get(variants::handle_variant_reflect),
        )
        .route(
            "/skills/{skill}/variants/{provider}/{model}",
            get(variants::handle_variant_detail),
        )
        .route(
            "/skills/{skill}/variants/{provider}/{model}/diff",
            get(variants::handle_variant_diff),
        )
        // Operational items (feature-gated behind MIKA_OPERATIONAL_PARTNER)
        .route(
            "/operational-items",
            get(dashboard::handle_operational_items),
        )
        // Variant mutation endpoints (still dashboard-auth for validate, promote needs internal)
        .route(
            "/skills/{skill}/variants/{provider}/{model}/validate",
            post(variants::handle_variant_validate),
        )
        .route(
            "/skills/{skill}/variants/{provider}/{model}/promote",
            post(variants::handle_variant_promote),
        )
        // Skill restore endpoint (mika#1584)
        .route(
            "/skills/{name}/restore",
            post(dashboard::handle_skill_restore),
        )
        // Permission-decision protocol (mika#1733 sub-C AC1): SSE stream +
        // POST-back correlation. See
        // `crates/mika-agent/docs/permission-decision-protocol-2026-07-06.md`.
        .route(
            "/dashboard/permissions/stream",
            get(permissions_stream::handle_permissions_stream),
        )
        .route(
            "/dashboard/permissions/{request_id}/decide",
            post(permissions_stream::handle_permission_decide),
        )
        // AskUserQuestion answer path (mika#1734 sub-D AC2). Sibling of
        // /decide on the same channel — see
        // `crates/mika-agent/docs/ask-user-question-bridge-2026-07-10.md`.
        .route(
            "/dashboard/permissions/{request_id}/answer",
            post(permissions_stream::handle_permission_answer),
        )
        // Task-event live stream (mika#1732 sub-B): SSE surface for task
        // lifecycle transitions. Emission landed at mika#1758 — this route
        // serves real frames, one per transition. The channel is attached
        // per-process from two sites, one of them `run_server` below; see
        // `tasks_stream`'s module doc for what a consumer may assume.
        .route(
            "/dashboard/tasks/stream",
            get(tasks_stream::handle_tasks_events_stream),
        )
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_dashboard_or_internal_token,
        ));

    // Rewind routes — internal token only, no CORS (server-to-server)
    let rewind_routes = Router::new()
        .route("/rewind/preview", post(rewind::handle_rewind_preview))
        .route("/rewind/execute", post(rewind::handle_rewind_execute))
        .route("/rewind/resolve", post(rewind::handle_rewind_resolve))
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_internal_token,
        ));

    // Ouverture de session (mika#1727, vol V2d-1a) — jeton interne seul.
    //
    // Groupe à part plutôt qu'une ligne de plus dans `rewind_routes` : ouvrir
    // une session n'est pas un rembobinage, et les deux surfaces n'évolueront
    // pas ensemble.
    //
    // Jeton interne seul, alors que le `GET /sessions` voisin accepte aussi le
    // jeton du tableau de bord : ouvrir une session écrit une ligne. C'est le
    // raisonnement d'`operator_v1_routes` ci-dessous — une mutation n'est pas
    // une lecture d'observabilité, même quand son chemin jouxte celui d'une
    // lecture. Deux déclarations pour un même chemin ne se marchent pas dessus :
    // `route_layer` ne s'applique qu'aux méthodes déjà posées sur le groupe.
    // Clore tombe du même côté qu'ouvrir : poser un `ended_at` écrit une ligne.
    // Compacter aussi, et son chemin est `/compact` et non
    // `/sessions/{id}/compact` : la compaction porte sur l'agent, pas sur une
    // session — `count_messages` et `replace_with_summary` sont restreints à
    // l'agent et ignorent les sessions (mika#1727, vol V2d-2).
    let session_routes = Router::new()
        .route("/sessions", post(sessions::handle_create_session))
        .route("/sessions/{id}/end", post(sessions::handle_end_session))
        .route("/compact", post(compact::handle_compact))
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_internal_token,
        ));

    // Lancement d'un run d'équipe (mika#1727 V4-a) — jeton interne SEUL. Un
    // groupe à lui seul, et non une route ajoutée à `operator_v1_routes` : la
    // clôture par `route_layer` est ce qui porte le critère 2, et la troisième
    // mutation du vol consiste exactement à remplacer `require_internal_token`
    // par `require_dashboard_or_internal_token` ici.
    let team_run_routes = Router::new()
        .route(
            "/teams/{name}/runs",
            post(team_runs::handle_create_team_run),
        )
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_internal_token,
        ));

    // Operator mutation routes under /api/v1 — internal token ONLY, never the
    // dashboard token. mika#2506: `iterate` spawns a pilot that writes on a
    // reviewed PR's branch; that is not an observability read, so it does not
    // belong in `dashboard_routes` even though its path sits beside
    // `/agents/{id}/budget`.
    let operator_v1_routes = Router::new()
        .route(
            "/agents/{id}/iterate",
            post(iterate_dispatch::handle_agent_iterate),
        )
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_internal_token,
        ));

    // A2A routes (no CORS — gateway handles external auth).
    // Accepts only MIKA_INTERNAL_TOKEN.
    let a2a_routes = Router::new()
        .route(
            "/a2a/{agent_name}",
            post(a2a::handle_a2a_jsonrpc).layer(RequestBodyLimitLayer::new(2 * 1024 * 1024)),
        )
        .route("/a2a/{agent_name}/agent.json", get(a2a::handle_agent_card))
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_internal_token,
        ));

    // Mutation routes (no CORS — gateway-to-agent only).
    // Accepts only MIKA_INTERNAL_TOKEN.
    let mutation_routes = Router::new()
        .route(
            "/message",
            post(handlers::handle_message).layer(RequestBodyLimitLayer::new(10 * 1024 * 1024)),
        )
        .route("/tasks/{id}/complete", post(handlers::handle_task_complete))
        .route("/tasks/{id}/cancel", post(handlers::handle_task_cancel))
        .route_layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_internal_token,
        ));

    // Merge dashboard + rewind into a single /api/v1 nest — no prefix conflict.
    // CORS applied after merge so both sub-routers are reachable (Axum .layer()
    // wraps the router as a service; merging after .layer() can shadow routes).
    mutation_routes
        .merge(a2a_routes)
        .nest(
            "/api/v1",
            dashboard_routes
                .merge(rewind_routes)
                .merge(session_routes)
                .merge(team_run_routes)
                .merge(operator_v1_routes)
                .layer(cors),
        )
        // Embedded dashboard SPA (no auth — static assets; SPA authenticates its own API calls)
        .nest("/dashboard", embedded_dashboard::dashboard_routes())
        // Root: redirect to dashboard (if enabled) or return JSON info
        .route("/", get(embedded_dashboard::handle_root))
        // Health endpoints are OUTSIDE auth layer (for health probes).
        // `/health` is the combined liveness+readiness (503 during startup).
        // `/healthz` is the K8s-convention pure liveness (always 200 when
        // router is up) — see mika#1735.
        .route("/health", get(handlers::handle_health))
        .route("/healthz", get(handlers::handle_healthz))
        // inject_request_meta must be inner to TraceLayer so that on the response
        // path it inserts RequestMeta into extensions BEFORE on_response reads them.
        .layer(middleware::from_fn(inject_request_meta))
        .layer(
            TraceLayer::new_for_http()
                .make_span_with(|request: &http::Request<_>| {
                    let path = request.uri().path();
                    let method = request.method();
                    if path == "/health" || path == "/healthz" {
                        tracing::debug_span!("http_request", %method, path)
                    } else {
                        tracing::info_span!("http_request", %method, path)
                    }
                })
                .on_response(
                    |response: &http::Response<_>, latency: Duration, span: &tracing::Span| {
                        let status = response.status().as_u16();
                        let is_debug = span
                            .metadata()
                            .is_some_and(|m| *m.level() == tracing::Level::DEBUG);
                        let (method, path) = response
                            .extensions()
                            .get::<RequestMeta>()
                            .map(|m| (m.method.as_str(), m.path.as_str()))
                            .unwrap_or(("unknown", "unknown"));
                        if status >= 500 {
                            tracing::warn!(status, method, path, ?latency, "response");
                        } else if is_debug {
                            tracing::debug!(status, method, path, ?latency, "response");
                        } else {
                            tracing::info!(status, method, path, ?latency, "response");
                        }
                    },
                )
                .on_failure(
                    // NOTE: on_failure fires on connection-level failures where no
                    // response is produced. RequestMeta is carried via response
                    // extensions, so it is unavailable here. Method and path remain
                    // accessible via the parent span's fields (nested in JSON output
                    // under `spans`). Connection-level failures are rare.
                    |error: tower_http::classify::ServerErrorsFailureClass,
                     latency: Duration,
                     _span: &tracing::Span| {
                        tracing::error!(
                            classification = %error,
                            ?latency,
                            "response failed"
                        );
                    },
                ),
        )
        .with_state(state)
}

/// Establish, for one agent at boot, whether the runtime serves the model the
/// repo declares — and leave behind the note the per-turn detector reads
/// (mika#2473 D1 + D2).
///
/// # Why this is a function and not four lines inside `init_agent`
///
/// Because the **sequence** is what can be wrong, and nothing else here can see
/// it. `find_well_known_agent` → `config_toml` → `declared_model` → `compare` →
/// `emit_model_drift` → `note_config_at_boot` was only ever exercised through
/// its constituent primitives, each of which has its own green test. Swap
/// `global_home` and `agent_home` at the `note_config_at_boot` call, drop the
/// emission, or compare against a record resolved for another agent, and the
/// crate still compiles and every one of those tests still passes — while the
/// boot note points at the wrong `config.toml` and D2 watches a file nobody
/// edits. Extracted, the assembly has a return value and a caller-visible
/// effect, so a test can assert both (`mika2473_the_boot_assembly_returns_the_check_and_takes_the_note`).
///
/// # What each step is for
///
/// The record says what the RUNTIME serves; the constant in
/// `well_known_agents.rs` says what the REPO declares. Until mika#2473 nothing
/// compared the two, and the cost of that silence is measured: mika-qa ran
/// glm-5.3 for weeks while the repo said glm-5.2, and the divergence surfaced as
/// a lost verdict on PR #2327 rather than as a line anyone could grep.
///
/// The declared side is read by the SAME key derivation as the resolved one
/// (`mika_common::llm::declared_model`, KTD6) — a second parser would be free to
/// diverge and report a *false* drift on a correct configuration, which is
/// strictly worse than none. The comparison is pure, and the emission is
/// `emit_model_drift`'s alone: the event's field names are a log format an
/// operator greps, and a format written at the call site is a format that
/// acquires a second spelling.
///
/// The boot note (D2) is taken HERE, where the record was just resolved, and not
/// at the first turn: a first turn can already be posterior to an edit, and a
/// note taken then would call the edited file the boot state. Without this call
/// `detect_config_change` is inert by construction (it keys on `agent_id` and
/// answers `None` when this process holds no note), which is what exempts an
/// agent this process never initialised — not the kind of turn.
///
/// # Reports, never refuses (KTD1)
///
/// No `?`, no `bail!`, no panic, and the return type is not a `Result`. The
/// drift on this fleet is a sequence of dated operator decisions, and refusing
/// to boot on a *valid* configuration is the failure mode this guard exists to
/// avoid becoming. `budget_guard` stays the only thing that refuses, and only on
/// an *invalid* pair.
fn establish_model_drift(
    agent_name: &str,
    global_home: &std::path::Path,
    agent_home: &std::path::Path,
    budget_record: &mika_common::llm::ResolvedBudgetRecord,
) -> mika_common::llm::ModelDriftCheck {
    let declared = crate::well_known_agents::find_well_known_agent(agent_name)
        .and_then(|spec| spec.config_toml)
        .and_then(mika_common::llm::declared_model);
    let model_drift = mika_common::llm::ModelDriftCheck::compare(declared.as_ref(), budget_record);
    mika_common::llm::emit_model_drift(agent_name, &model_drift);
    mika_common::llm::note_config_at_boot(agent_name, global_home, agent_home, budget_record);
    model_drift
}

/// Initialize a single agent and return its AgentState with a running TaskEngine.
///
/// Uses the shared container database at `{global_home}/data/mika.db`.
/// Loads per-agent settings via `Settings::load_for_agent()` so each agent gets
/// its own LLM provider (respecting per-agent `config.toml` overrides). See #323.
/// Per-agent `.env` values are injected via `Settings::load_for_agent()` — no
/// process env mutation needed. See #430.
#[allow(clippy::too_many_arguments)]
async fn init_agent(
    agent_name: &str,
    agent_home: &std::path::Path,
    global_home: &std::path::Path,
    tool_registry: &Arc<crate::tools::ToolRegistry>,
    gateway_url: &str,
    internal_token: &secrecy::SecretString,
    http_client: &reqwest::Client,
    embedding_client: Option<EmbeddingClient>,
    brave_api_key: Option<String>,
    disable_bundled_skills: bool,
    pr_reviews_posted: Arc<dashmap::DashMap<String, std::collections::HashSet<String>>>,
) -> Result<AgentState> {
    // Load per-agent settings (global config.toml → agent config.toml → env vars
    // → agent .env). Settings::load_for_agent injects per-agent .env as a config
    // source (#430), so each agent gets its own secrets (e.g., MIKA_GITHUB_APP_*)
    // without polluting the process environment — and since mika#2218 that source
    // is added LAST, so this daemon's own environment cannot shadow an identity
    // secret an agent set for itself. See `Settings::load_for_agent`.
    let agent_settings = Settings::load_for_agent(global_home, agent_home)?;
    // mika#2293 — say which plafond/envelope this agent actually got, and
    // through which door of the cascade. Emitted HERE, where the agent's name
    // is already in hand, rather than inside `create_provider_with_budget`,
    // which is a free function that knows neither agent nor home (F2). Before
    // `make_llm_provider` on purpose: a pair so broken that provider
    // construction refuses is exactly the case whose budget we want on record.
    //
    // Out of scope, and deliberately: the per-skill `[llm]` override path
    // (`agent_loop`'s `make_provider_for`) emits nothing. mika#2293 asks about
    // an agent's *nominal* budget, not what a skill overrides for one turn.
    //
    // mika#2457 — the record is KEPT, not just emitted. `GET /api/v1/agents/
    // {id}/budget` serves this exact value, so the answer an operator reads is
    // the one this init resolved, at the instant it stamped `resolved_at`.
    // Resolving a second time at request time would read the *reader's* process
    // environment and could report a setting that is not in force.
    let budget_record =
        mika_common::llm::resolve_llm_budget_record(agent_name, global_home, agent_home);
    mika_common::llm::emit_llm_budget_resolved(&budget_record);

    // mika#2473 D1 + D2, assembled in one place so the assembly can be tested as
    // one thing. See `establish_model_drift` for what the sequence is and why
    // each step sits where it does.
    let model_drift = establish_model_drift(agent_name, global_home, agent_home, &budget_record);
    let github_token = agent_settings.agent_github_token().map(String::from);
    let agent_llm = agent_settings.make_llm_provider()?;
    let db_path = home::container_db_path(global_home);
    std::fs::create_dir_all(db_path.parent().unwrap())?;
    let mut db = Database::open(&db_path)?;
    let identity = crate::prompt::load_identity(agent_home);
    let kg_config = crate::kg::config::resolve_per_agent_docs_root(&identity, &agent_settings)
        .with_context(|| format!("failed to resolve [kg] config for agent {agent_name}"))?;
    // Resolve the canonical session for singleton agents (mika#1401). `Some` only
    // when `[session] singleton = true`; the `/send` handler reuses this session
    // instead of minting a fresh UUID per message.
    let canonical_session_id = crate::prompt::resolve_canonical_session_id(&identity, agent_name);
    db.register_agent(
        agent_name,
        &identity.name,
        agent_home.to_str().unwrap_or(""),
    )?;
    startup::seed_core_memory_if_empty(&db, agent_home, agent_name)?;
    startup::seed_bundled_skills_if_needed(agent_home, disable_bundled_skills);
    if agent_settings.dev_mode {
        // One-time migration: delete stale denylist rows for agents that
        // moved to identity-driven [skills].allowlist (#815). Idempotent
        // via schema_meta marker — no-op after first successful run.
        crate::well_known_agents::migrate_well_known_to_identity_allowlist(&mut db);
        crate::well_known_agents::seed_well_known_skill_overrides(&mut db, agent_name);
    }
    let async_db = AsyncDatabase::new_with_agent(db, agent_name);

    let skills_dir = agent_home.join("skills");
    // Migrate legacy .disabled marker files to DB (one-shot, idempotent).
    if let Err(e) =
        crate::skills::migrate_disabled_markers_async(&skills_dir, &async_db, agent_name).await
    {
        tracing::warn!(error = %e, "failed to migrate .disabled markers");
    }
    // The reference sequence of the whole fleet, now carried by the single
    // assembler (mika#2889) so every hot reload replays this exact order.
    let overrides = async_db
        .get_skill_overrides(agent_name)
        .await
        .unwrap_or_default();
    let skill_registry = Arc::new(crate::skills::assembly::assemble_agent_registry(
        &skills_dir,
        &identity,
        &overrides,
        agent_name,
    ));

    let engine_sender = GatewayMessageSender::new(
        gateway_url.to_string(),
        internal_token.clone(),
        async_db.clone(),
        http_client.clone(),
        None,
        Some(agent_name.to_string()),
        None,
        agent_settings.customer_id.clone(),
    )
    // The task-engine rail carries the dispatch-stall P0 (`agent_loop`), so it
    // must know the escalation chat too (mika#1381).
    .with_escalation_chat_id(agent_settings.operator_escalation_chat_id);
    let engine_sender: Arc<dyn MessageSender> = Arc::new(engine_sender);

    let skills_dirty = Arc::new(AtomicBool::new(false));
    let agent_lock = Arc::new(tokio::sync::Mutex::new(()));
    let github_app = mika_common::github_app::GitHubApp::from_settings(&agent_settings);

    // mika#1962 — the single authorized `from_env()` read on the server side.
    // Every downstream consumer (ToolContext, TaskDispatcher, team runs) reads
    // this cached value instead, so a mid-runtime env change cannot flip the
    // tier of an already-running agent.
    let tier = mika_common::home::AgentTier::from_env();
    // mika#2290 — the single authorized `Deployment::from_env()` read, on the
    // same trajectory and for the same reason. `grep -rn 'Deployment::from_env()'
    // crates/mika-agent/src/` must return no production hit outside this site
    // (AC7); a hit elsewhere means a per-turn consumer stopped reading the cache.
    let deployment = mika_common::home::Deployment::from_env();

    let dispatcher = Arc::new(TaskDispatcher {
        db: async_db.clone(),
        tier,
        deployment,
        llm: agent_llm.clone(),
        tools: tool_registry.clone(),
        skills: skill_registry.clone(),
        home_dir: agent_home.to_path_buf(),
        // mika#2329 — le home global, pour le fichier sentinelle du STOP à chaud.
        // `home_dir` juste au-dessus est per-agent ; le précédent maison des
        // fichiers d'état (`state/pilot-gitconfig`, `state/pr-origin-epoch`) est
        // global. `global_home` est déjà un paramètre de cette fonction, donc le
        // câblage n'a rien à dériver.
        global_home_dir: global_home.to_path_buf(),
        message_sender: Some(engine_sender),
        embedding_client: embedding_client.clone(),
        brave_api_key,
        github_token,
        gateway_url: Some(gateway_url.to_string()),
        internal_token: Some(internal_token.expose_secret().to_string()),
        github_app: github_app.clone(),
        skills_dirty: skills_dirty.clone(),
        agent_lock: Some(agent_lock.clone()),
        // Server mode: engine dispatches callbacks via dispatch_undelivered_callbacks().
        // The agent_lock serializes concurrent dispatch attempts.
        cli_mode: false,
        settings: agent_settings.clone(),
        pr_reviews_posted: Some(pr_reviews_posted),
        // mika#2329 — état initial « non armé ». Perdu au redémarrage à dessein :
        // un process neuf re-photographie l'état qu'il trouve et écrit une
        // transition si le STOP est déjà armé au premier tick.
        auto_pull_stop_armed: AtomicBool::new(false),
        worktree_reap_stop_armed: AtomicBool::new(false),
        proactive_budget_reported: std::sync::Mutex::new(None),
    });

    let task_engine = Arc::new(tokio::sync::Mutex::new(TaskEngine::new(
        async_db.clone(),
        dispatcher.clone(),
    )));

    // Load MCP configuration and connect to configured servers.
    // Reads from the operator-shell scoped path (mika#1737 AC3); runs the
    // AC5 migration from `{agent_home}/mcp.json` if the operator-shell
    // path does not yet exist. Migration failure is non-fatal — server
    // proceeds with whatever config is loadable.
    if let Err(e) = crate::mcp::config::McpConfig::migrate_from_agent_home_if_needed(agent_home) {
        tracing::warn!(error = %e, "mika#1737 AC5 MCP migration failed at server init");
    }
    // mika#1764: fail-open on load errors — MCP is a bolt-on capability
    // and a corrupt operator-shell file must not wedge server startup.
    // The strict `load_operator_shell` remains available for the validate
    // path where the operator needs to see the parse error.
    let mcp_config = crate::mcp::config::McpConfig::load_operator_shell_or_empty();
    let mcp_manager = if mcp_config.mcp_servers.is_empty() {
        None
    } else {
        let manager = crate::mcp::McpManager::connect_all(&mcp_config).await;
        if manager.has_connections() {
            Some(manager)
        } else {
            None
        }
    };

    // Bounded webhook queue (mika#1870), sized from effective per-agent config.
    let webhook_queue_v2 = Arc::new(webhook_queue_v2::WebhookQueue::new(
        agent_settings.effective_webhook_queue_max_depth(),
        std::time::Duration::from_millis(agent_settings.effective_webhook_queue_block_timeout_ms()),
    ));

    // Bounded A2A wait line (mika#2163), sized from effective per-agent config.
    // Sits beside `agent_lock`: the lock serialises turns, this bounds how many
    // callers may be waiting for it before the gate refuses.
    let a2a_wait_slots = Arc::new(tokio::sync::Semaphore::new(
        agent_settings.effective_a2a_queue_max_depth(),
    ));

    let agent_state = AgentState {
        db: async_db,
        tier,
        deployment,
        skills: std::sync::Mutex::new(skill_registry),
        skills_dirty,
        skill_nudge: Arc::new(crate::agent_loop::skill_nudge::SkillNudgeState::default()),
        task_engine,
        dispatcher,
        agent_lock,
        a2a_wait_slots,
        home_dir: agent_home.to_path_buf(),
        embedding_client,
        mcp_manager,
        settings: agent_settings,
        llm: agent_llm,
        github_app,
        webhook_queue: Arc::new(tokio::sync::Mutex::new(Vec::new())),
        webhook_queue_v2,
        sync_debounce: Arc::new(sync_debounce::SyncDebounce::default()),
        kg_config,
        canonical_session_id,
        budget_record: Arc::new(budget_record),
        model_drift: Arc::new(model_drift),
    };

    debug!(agent = agent_name, home = %agent_home.display(), "initialized agent");

    Ok(agent_state)
}

/// Run background startup cleanup tasks (pruning, compaction, backfill).
///
/// These are slow operations moved out of the hot path. Runs concurrently with
/// the main server after `ready` is set.
async fn startup_cleanup(db: AsyncDatabase, embedding_client: Option<EmbeddingClient>) {
    /// Max items per `embed_batch()` API call — conservative to avoid rate limits.
    const EMBEDDING_BACKFILL_BATCH_SIZE: usize = 100;

    // Prune old heartbeat sends (> 7 days)
    if let Err(e) = db.prune_old_heartbeat_sends(7).await {
        warn!(error = %e, "failed to prune old heartbeat sends");
    }

    // Prune old reflection runs (> 90 days)
    if let Err(e) = db.prune_old_reflection_runs(90).await {
        warn!(error = %e, "failed to prune old reflection runs");
    }

    // Compact old memory events into monthly summaries. The retention is a named
    // constant because mika#2242's reader derives its lookup window from it —
    // two literals would let the window outlive the ledger in silence.
    match db
        .compact_old_audit_events(crate::evidence::audit::AUDIT_RETENTION_DAYS)
        .await
    {
        Ok(deleted) if deleted > 0 => {
            // Ici se tenait un `db.vacuum()`, retiré par mika#2735. C'était le
            // plus exposé des deux sites du chemin de démarrage : celui de la
            // migration v56 tournait avant toute autre connexion, celui-ci
            // tourne dans une tâche fire-and-forget lancée **après** `ready`,
            // donc en concurrence avec tout le tick du moteur et avec une
            // connexion par agent. Il n'était pas gardé par une version de
            // schéma : il repartait à chaque démarrage dès que la compaction
            // avait supprimé au moins une ligne.
            //
            // Conséquence assumée : l'espace que cette compaction libère reste
            // dans la *freelist* du fichier jusqu'au compactage opérateur
            // (`docs/deployment.md` § 4b). SQLite le réutilisera pour
            // les écritures suivantes ; il ne revient pas au système de
            // fichiers.
            info!(deleted, "compacted old audit events");
        }
        Ok(_) => {}
        Err(e) => warn!(error = %e, "failed to compact old audit events"),
    }

    // Warn if DB is growing large
    match db.db_size_bytes().await {
        Ok(size) if size > DB_SIZE_WARN_BYTES => {
            warn!(
                size_bytes = size,
                threshold_bytes = DB_SIZE_WARN_BYTES,
                "database size exceeds threshold"
            );
        }
        Err(e) => warn!(error = %e, "failed to check database size"),
        _ => {}
    }

    // Backfill search index if empty (one-time migration for existing data)
    if let Ok(0) = db.count_search_content().await
        && let Ok(facts) = db.get_all_facts_for_indexing().await
        && !facts.is_empty()
    {
        info!(count = facts.len(), "backfilling search index");
        for (source_type, source_id, content) in &facts {
            let _ = db
                .index_content(source_type, Some(*source_id), content)
                .await;
        }
        info!("search index backfill complete");
    }

    // Backfill embeddings for rows missing them (idempotent, runs every startup)
    if let Some(ref client) = embedding_client {
        match db.get_unembedded_content().await {
            Ok(unembedded) if !unembedded.is_empty() => {
                info!(
                    count = unembedded.len(),
                    "backfilling embeddings for search content"
                );
                for chunk in unembedded.chunks(EMBEDDING_BACKFILL_BATCH_SIZE) {
                    let texts: Vec<&str> = chunk.iter().map(|(_, c)| c.as_str()).collect();
                    match client.embed_batch(&texts).await {
                        Ok(embeddings) => {
                            for ((id, _), emb) in chunk.iter().zip(embeddings) {
                                if let Err(e) = db.index_embedding(*id, emb).await {
                                    warn!(content_id = id, error = %e, "failed to store embedding");
                                }
                            }
                        }
                        Err(e) => {
                            warn!(error = %e, "embedding batch failed, will retry on next startup");
                            break;
                        }
                    }
                }
                info!("embedding backfill complete");
            }
            Err(e) => {
                warn!(error = %e, "failed to query unembedded content");
            }
            _ => {}
        }
    }
}

/// Start the Mika HTTP server.
///
/// Discovers all agents in the home directory, initializes each one,
/// then binds to the configured port and serves until SIGTERM/Ctrl-C.
pub async fn run_server(settings: &Settings) -> Result<()> {
    let global_home = &settings.home_dir;
    let is_pretty = settings.log_format == "pretty";

    if is_pretty {
        mika_common::logging::print_banner("mika-spirit", env!("CARGO_PKG_VERSION"));
    }

    // mika#2446 R-2 — la version réellement en exécution, dans le journal.
    //
    // Le banner ci-dessus sert un autre public : il ne part que sur **stdout**,
    // uniquement en format `pretty`, et ne porte que la version sémantique —
    // jamais `GIT_HASH`. Un opérateur qui lit `$MIKA_SPIRIT_LOG_FILE` ne pouvait
    // donc pas établir quel commit tourne, ce que la surface opérateur de
    // mika#2337 lui demande pourtant de faire en premier.
    //
    // Émis **une fois par processus, sur toutes les branches, y compris saine** —
    // doctrine mika#2293 : un réglage qu'on ne peut pas observer n'est pas un
    // réglage, c'est un espoir. Et son **absence** est elle-même de
    // l'information : un journal qui tourne sans cette ligne dit que le binaire
    // servi est antérieur à ce correctif (classe mika#2340) — établir le
    // déploiement avant toute conclusion sur le routage.
    {
        let attribution = task_engine::dispatcher::binary_attribution();
        info!(
            target: "mika::otel",
            event = "task_engine_trigger_registry",
            version = %attribution.version,
            git_hash = %attribution.git_hash,
            process_id = attribution.process_id,
            process_name = %attribution.process_name,
            routable_triggers = %attribution.routable_triggers,
            "mika-spirit starting: this binary routes these run_skill triggers"
        );
    }

    // Auto-migrate to multi-agent layout if needed
    home::migrate_to_multi_agent(global_home)?;

    // mika#1962 — boot-time assertion that on-disk family provisioning agrees
    // with the process tier env. Runs here, after the migration that creates
    // `agents/<name>/` and before any agent is initialized: scanning earlier
    // would read a pre-migration layout and find nothing. Fails startup rather
    // than letting a family being run under operator semantics silently.
    tier_guard::assert_family_tier_env_consistency(
        global_home,
        mika_common::home::AgentTier::from_env(),
    )?;

    // Auto-provision well-known dev agents if dev_mode is enabled
    if settings.dev_mode {
        crate::well_known_agents::provision_well_known_agents(
            global_home,
            settings,
            settings.disable_agent_provisioning,
        );
    }

    // mika#2293 — boot-time refusal of a half-configured `(plafond, envelope)`
    // pair. Runs here, after provisioning has written the per-agent
    // `config.toml` that carries the pair and before any agent is initialized:
    // scanning earlier would validate the previous boot's state. Fails startup
    // rather than letting half the fleet go silent at its first LLM call while
    // the other half keeps answering — the failure shape that reads like a
    // provider outage and is not one.
    budget_guard::assert_llm_budgets_valid(global_home)?;

    // mika#2871 AC3 — même geste, même raison, pour la porte P0 de fabrication
    // armée sans chat d'escalade. Ici et pas ailleurs : la garde lit le
    // `config.toml` par agent que le provisionnement vient d'écrire, et elle doit
    // précéder `init_agent`, qui est l'endroit où le `GatewayMessageSender` reçoit
    // son chat d'escalade — refuser après aurait laissé le premier P0 partir chez
    // l'utilisateur final avant que quiconque lise le refus.
    fabrication_p0_guard::assert_fabrication_p0_arming_valid(global_home)?;

    // mika#2978 — le cinquième membre de la famille `log_*_gate_state`, et il
    // vient **ici** et non avec les quatre autres ci-dessous : la garde qu'on
    // vient de passer a établi que *si* la porte est armée, *alors* elle a une
    // route, donc la ligne peut dire les deux faits ensemble — « armée, et routée
    // vers tel canal » — sans re-résoudre la cascade pour la valider.
    //
    // Sa polarité est celle de `log_pass_evidence_gate_state` par la lettre et
    // celle des trois autres par l'esprit : la porte part désarmée
    // (Fire-Disposition mika#1574), mais l'état livré est l'état **sûr**, donc
    // c'est l'état ARMÉ qui est la dérogation et qui parle. Le silence veut dire
    // « désarmée ». Une ligne par agent armé, jamais agrégée : désarmer se fait
    // dans le `config.toml` d'un agent, pas de la flotte.
    fabrication_p0_guard::log_fabrication_p0_gate_state(global_home);

    // mika#2455 — say, once at startup, that the CI↔verdict gate is disarmed.
    // Silent when armed: a line per boot on a healthy fleet is the churn the
    // mika#2131 doctrine bounds, while the silence of a *disarmed* gate reads
    // exactly like the silence of a healthy one (mika#2205).
    crate::evidence::guards::log_qa_ci_coherence_gate_state();

    // mika#2519 — same gesture, same reason, for the verdict↔dependabot gate.
    crate::evidence::guards::log_dependabot_verdict_gate_state();

    // mika#2687 — same gesture again, for the verdict↔guard-citation gate. Its
    // STOP is `MIKA_PIPELINE_GROUNDING_GATE=0` + restart, and an operator who
    // pulled it needs the boot log to say so: a `block[pipeline]` that goes out
    // ungrounded is then the declared state, not a regression.
    crate::evidence::guards::log_pipeline_grounding_gate_state();

    // mika#2961 — le second membre de cette famille, et **la polarité inverse**
    // de ses quatre voisins ci-dessus : il est désarmé par défaut, donc sa ligne
    // de démarrage décrit le cas NOMINAL, pas une dérogation. D'où l'absence de
    // ligne qui veut dire « armé », à l'envers de `log_pipeline_grounding_gate_state`
    // juste au-dessus — ce qui est aussi pourquoi la ligne est obligatoire : sans
    // elle, un `pass` sans preuve pipeline passerait sans que rien n'ait dit que
    // le garde dort. L'ouverture est `MIKA_QA_PASS_EVIDENCE_GATE=1` + redémarrage,
    // et elle revient à Vincent.
    crate::evidence::guards::log_pass_evidence_gate_state();

    // Warn if embedded dashboard is enabled but no assets were compiled in
    if settings.dashboard_enabled && !embedded_dashboard::has_embedded_assets() {
        warn!(
            "MIKA_DASHBOARD_ENABLED=true but no dashboard assets are embedded in the binary. \
             Build the dashboard first: npm run build --prefix dashboard && cargo build"
        );
    }

    let http_client = reqwest::Client::new();
    let global_github_app = mika_common::github_app::GitHubApp::from_settings(settings);
    let mut tool_registry = tools::default_tools();
    for tool in tools::management_tools_if_needed(
        global_home,
        settings,
        http_client.clone(),
        global_github_app.clone(),
    ) {
        tool_registry.register(tool);
    }
    let tool_registry = Arc::new(tool_registry);
    let ready = Arc::new(AtomicBool::new(false));

    // Validate required settings for server mode
    let gateway_url = settings.routing_url.clone().ok_or_else(|| {
        anyhow!(
            "MIKA_ROUTING_URL is required in server mode. \
             Run `mika setup --mode server` to configure, or set the env var directly."
        )
    })?;

    // Validate gateway URL is well-formed and uses http(s) scheme
    let parsed_url = reqwest::Url::parse(&gateway_url)
        .map_err(|e| anyhow!("MIKA_ROUTING_URL is not a valid URL: {e}"))?;
    if !matches!(parsed_url.scheme(), "http" | "https") {
        return Err(anyhow!("MIKA_ROUTING_URL must use http or https scheme"));
    }

    let internal_token = settings.internal_token.clone().ok_or_else(|| {
        anyhow!(
            "MIKA_INTERNAL_TOKEN is required in server mode. \
             Run `mika setup --mode server` to configure, or set the env var directly."
        )
    })?;

    let dashboard_token = settings.dashboard_token.clone();
    if dashboard_token.is_some() {
        info!("dashboard token configured — dashboard routes use separate auth");
    }

    let embedding_client = settings.make_embedding_client();
    if embedding_client.is_some() {
        info!("Layer 3 vector search enabled (embedding client configured)");
    }

    // Discover and initialize all agents
    let agents: dashmap::DashMap<String, Arc<AgentState>> = dashmap::DashMap::new();

    // Session-scoped PR review dedup map (#821). Created once, shared across
    // all agents via their TaskDispatchers and AppState.
    let pr_reviews_posted: Arc<dashmap::DashMap<String, std::collections::HashSet<String>>> =
        Arc::new(dashmap::DashMap::new());

    let agent_names = agent::list_agents(global_home);

    if agent_names.is_empty() {
        // No agents found — initialize default agent
        if !home::container_db_path(global_home).exists() {
            let default_home = home::resolve_agent_home(global_home, agent::DEFAULT_AGENT);
            let agent_state = init_agent(
                agent::DEFAULT_AGENT,
                &default_home,
                global_home,
                &tool_registry,
                &gateway_url,
                &internal_token,
                &http_client,
                embedding_client.clone(),
                settings
                    .brave_api_key
                    .as_ref()
                    .map(|s| s.expose_secret().to_string()),
                settings.disable_bundled_skills,
                pr_reviews_posted.clone(),
            )
            .await?;
            agents.insert(agent::DEFAULT_AGENT.to_string(), Arc::new(agent_state));
        }
    } else {
        for name in &agent_names {
            let agent_home = agent::agent_dir(global_home, name);
            match init_agent(
                name,
                &agent_home,
                global_home,
                &tool_registry,
                &gateway_url,
                &internal_token,
                &http_client,
                embedding_client.clone(),
                settings
                    .brave_api_key
                    .as_ref()
                    .map(|s| s.expose_secret().to_string()),
                settings.disable_bundled_skills,
                pr_reviews_posted.clone(),
            )
            .await
            {
                Ok(agent_state) => {
                    agents.insert(name.clone(), Arc::new(agent_state));
                }
                Err(e) => {
                    // mika#2876 — le sigil `%` de `tracing` est un `Display`, et
                    // sur une erreur `anyhow` `Display` ne rend que le contexte le
                    // plus externe : la cause posée sous un `.with_context(...)`
                    // disparaît du log. `{e:#}` aplatit la chaîne `source()`
                    // entière. Message, champs et niveau inchangés — les greps
                    // opérateur portent sur ce littéral.
                    let chain = format!("{e:#}");
                    warn!(agent = name, error = %chain, "failed to initialize agent, skipping");
                }
            }
        }
    }

    let mut default_agent = home::read_active_agent(global_home);
    {
        let agent_names: Vec<_> = agents.iter().map(|r| r.key().clone()).collect();
        info!(
            agents = ?agent_names,
            default = %default_agent,
            "discovered {} agent(s)",
            agent_names.len()
        );
    }

    // Validate the active agent exists; fall back to the first available agent
    // if the active_agent file points to a name that no longer exists.
    if agents.get(&default_agent).is_none() {
        // Extract the fallback key out of the DashMap iter scrutinee so the
        // shard-lock guard is released before we branch (clippy::sig_drop, #1724).
        let fallback = agents.iter().next().map(|r| r.key().clone());
        if let Some(fallback) = fallback {
            warn!(
                requested = %default_agent,
                fallback = %fallback,
                "active agent not found, falling back"
            );
            default_agent = fallback;
            let _ = home::write_active_agent(global_home, &default_agent);
        } else {
            anyhow::bail!("no agents available");
        }
    }

    // Create an unscoped dashboard DB handle that shares the same DB thread
    // as the default agent. Dashboard queries don't filter by agent_id.
    let dashboard_db = agents
        .get(&default_agent)
        .expect("default agent must exist")
        .value()
        .db
        .clone();

    // Defense-in-depth for mika#636: periodic WAL checkpoint forces the
    // dashboard connection to advance past any held WAL snapshot, ensuring
    // writes from other processes (e.g. `mika ask`) become visible.
    checkpoint::spawn_dashboard_checkpoint_task(dashboard_db.clone());

    // Domain graph rebuild: populate kg_entities and kg_relationships from
    // authoritative sources (skill manifests, tool registry, MCP, agent configs).
    // Runs once per server boot, after all agents are initialized. Failures are
    // logged — the server continues to boot with stale or empty KG data.
    {
        let default_state = agents
            .get(&default_agent)
            .expect("default agent must exist")
            .value()
            .clone();
        // Clone the Arc<SkillRegistry> and drop the MutexGuard before the await
        // to avoid holding a std::sync::Mutex across an async boundary.
        let skill_reg = default_state.skills.lock().expect("skills lock").clone();
        let agent_infos: Vec<crate::kg::domain_builder::AgentInfo> = agents
            .iter()
            .map(|entry| crate::kg::domain_builder::AgentInfo {
                name: entry.key().clone(),
                role: None,
                model: Some(entry.value().llm.model_name().to_string()),
            })
            .collect();
        let builder = crate::kg::domain_builder::DomainGraphBuilder::new(
            &dashboard_db,
            &skill_reg,
            &tool_registry,
            default_state.mcp_manager.as_ref(),
            &agent_infos,
        );
        match builder.rebuild().await {
            // mika#1833 R6 — ce site porte le même nom d'événement que celui
            // de `DomainGraphBuilder::rebuild`, et donc les mêmes champs de
            // recensement : sans quoi le `jq '{entities_total, per_type}'` de
            // la sonde S2 rendrait `null` une fois sur deux, ce qui se lit
            // exactement comme un binaire antérieur au correctif.
            Ok(stats) => {
                let per_type =
                    crate::kg::domain_builder::census_json(stats.entities_total_per_type.as_ref());
                info!(
                    event = "domain_rebuild_complete",
                    added = stats.entities_added,
                    updated = stats.entities_updated,
                    removed = stats.entities_removed,
                    depends_on = stats.edges_depends_on,
                    provides = stats.edges_provides,
                    entities_total = stats.entities_total,
                    per_type = per_type.as_deref(),
                    duration_ms = stats.duration_ms,
                    "domain graph ready"
                )
            }
            Err(e) => warn!(
                error = %e,
                "domain graph rebuild failed; KG queries may return stale results until next restart"
            ),
        }
    }

    // Lexical graph ingestion: chunk docs per agent, index into
    // search_content for hybrid search. Runs after domain rebuild so each
    // KG layer's startup work composes cleanly for #690+.
    //
    // Per-agent docs_root resolved from identity.toml [kg] section (#778).
    // Agents with matching docs_root share a corpus via docs_root_hash (v27).
    // Agents with [kg] enabled=false are skipped entirely.
    //
    // Graceful shutdown token for KG background tasks (#802).
    // Cancelled on SIGTERM/Ctrl-C before tick handle abort, giving
    // in-flight batches a cooperative exit point.
    let kg_shutdown_token = CancellationToken::new();
    let mut kg_tick_handles: Vec<tokio::task::JoinHandle<()>> = Vec::new();
    {
        // Snapshot (name, state) before the awaits below so the DashMap shard
        // locks are released before any .await runs (clippy::await_holding, #1724).
        // Startup-only path — DashMap is not mutated concurrently here.
        let kg_lexical_entries: Vec<(String, Arc<AgentState>)> = agents
            .iter()
            .map(|r| (r.key().clone(), r.value().clone()))
            .collect();
        for (agent_name, agent_state) in &kg_lexical_entries {
            let KgAgentConfig::Enabled { ref corpora } = agent_state.kg_config else {
                info!(
                    agent = agent_name.as_str(),
                    event = "lexical_ingest_disabled",
                    reason = ?agent_state.kg_config,
                    "KG lexical ingestion disabled — shared-corpus rows remain in DB; \
                     use `mika kg purge --agent <name>` to clean up (#779)"
                );
                continue;
            };

            for (corpus_idx, corpus) in corpora.iter().enumerate() {
                let docs_root = &corpus.docs_root;
                let docs_root_hash = &corpus.docs_root_hash;

                // CwdDefault paths may not exist on disk — warn-and-skip per #738 policy.
                if !docs_root.exists() {
                    info!(
                        agent = agent_name.as_str(),
                        docs_root = %docs_root.display(),
                        corpus_index = corpus_idx,
                        corpus_count = corpora.len(),
                        "docs_root not found — skipping lexical ingestion for this corpus"
                    );
                    continue;
                }

                // Register agent-corpus mapping (#798).
                if let Err(e) = agent_state
                    .db
                    .register_agent_corpus(
                        agent_name,
                        docs_root_hash,
                        &docs_root.display().to_string(),
                    )
                    .await
                {
                    warn!(
                        error = %e,
                        agent = agent_name.as_str(),
                        docs_root_hash = docs_root_hash.as_str(),
                        "failed to register agent corpus mapping"
                    );
                }

                // Drift WARN: first-run corpus with no prior ingestion (#778 R9).
                match agent_state
                    .db
                    .count_chunks_for_docs_root_hash(docs_root_hash)
                    .await
                {
                    Ok(0) => {
                        warn!(
                            agent = agent_name.as_str(),
                            docs_root = %docs_root.display(),
                            docs_root_hash = docs_root_hash.as_str(),
                            corpus_index = corpus_idx,
                            corpus_count = corpora.len(),
                            "agent docs_root_hash has no matching rows in shared corpus \
                             — first-run ingestion will populate"
                        );
                    }
                    Ok(_) => {}
                    Err(e) => {
                        warn!(
                            agent = agent_name.as_str(),
                            error = %e,
                            "failed to check corpus drift; continuing with ingestion"
                        );
                    }
                }

                let ingestor = crate::kg::lexical_ingestor::LexicalIngestor::new(
                    agent_state.db.clone(),
                    docs_root.clone(),
                    None,
                );
                match ingestor.ingest_all().await {
                    Ok(stats) => info!(
                        event = "lexical_ingest_complete",
                        agent_id = %agent_name,
                        docs_root = %docs_root.display(),
                        docs_root_hash = docs_root_hash.as_str(),
                        corpus_index = corpus_idx,
                        corpus_count = corpora.len(),
                        docs_scanned = stats.docs_scanned,
                        docs_ingested = stats.docs_ingested,
                        docs_skipped = stats.docs_skipped_unchanged,
                        docs_pruned = stats.docs_pruned,
                        chunks_added = stats.chunks_added,
                        duration_ms = stats.duration_ms,
                        "lexical ingestion ready"
                    ),
                    Err(e) => warn!(
                        error = %e,
                        agent_id = %agent_name,
                        "lexical ingestion failed; chunks may be stale until next restart"
                    ),
                }
            }
        }

        // Subject graph extraction: LLM-based NER + fact triples from
        // previously-ingested chunks (#690). Runs asynchronously in the
        // background after lexical ingestion — does not block server readiness.
        // Per D2: startup extraction spawns one background task per agent.
        //
        // The extraction LLM is also passed to the periodic tick (#1052) so
        // corpora that don't fully drain at startup get 48 more extraction
        // opportunities per day.
        let kg_batch_budget = settings.effective_kg_batch_budget();
        let extraction_llm_for_tick: Option<Arc<dyn mika_common::llm::LlmProvider>> =
            match settings.make_kg_extraction_provider() {
                Some(Ok(llm)) => Some(llm),
                Some(Err(e)) => {
                    warn!(
                        error = %e,
                        event = "extraction_llm_disabled",
                        "failed to create KG extraction provider — extraction disabled"
                    );
                    None
                }
                None => None,
            };
        match extraction_llm_for_tick.clone() {
            Some(extraction_llm) => {
                // #757 R4: advise operators when KG extraction resolves to
                // Anthropic (expensive for bulk NER). Fires once per startup.
                if extraction_llm
                    .provider_name()
                    .eq_ignore_ascii_case("anthropic")
                {
                    warn!(
                        event = "kg_anthropic_provider",
                        scope = "extraction",
                        provider = "anthropic",
                        model = %extraction_llm.model_name(),
                        "KG extraction is using Anthropic — typically ~10× more expensive than \
                         OpenRouter equivalents for bulk NER. Consider \
                         MIKA_KG_EXTRACTION_MODEL=openrouter/<model> for cost-sensitive deployments."
                    );
                }
                for entry in agents.iter() {
                    let agent_name = entry.key();
                    let agent_state = entry.value();
                    let KgAgentConfig::Enabled { ref corpora } = agent_state.kg_config else {
                        info!(
                            agent = agent_name.as_str(),
                            event = "extraction_disabled",
                            reason = ?agent_state.kg_config,
                            "KG subject extraction disabled"
                        );
                        continue;
                    };

                    // Per-corpus fair budget allocation (#962) — sibling of resolver fairness (#927).
                    let db = agent_state.db.clone();
                    let llm = extraction_llm.clone();
                    let agent_name_clone = agent_name.clone();
                    let budget = kg_batch_budget;
                    let corpora_clone: Vec<_> =
                        corpora.iter().map(|c| c.docs_root.clone()).collect();
                    let corpus_count = corpora_clone.len();

                    let extraction_agent = agent_name_clone.clone();
                    let handle = tokio::spawn(async move {
                        // mika#1833 — sous budget nul la phase est désarmée, et
                        // le court-circuit précède les requêtes de comptage
                        // ci-dessous, comme au tick. `kg_budget_resolved` dit
                        // déjà `extraction_armed = false` pour cet agent.
                        if crate::kg::budget::phase_is_disabled(budget) {
                            return;
                        }

                        // Phase 1: Count pending docs per corpus.
                        let mut corpus_pending: Vec<u32> = Vec::new();
                        let mut extractors: Vec<crate::kg::subject_extractor::SubjectExtractor> =
                            Vec::new();
                        for docs_root in &corpora_clone {
                            let extractor = crate::kg::subject_extractor::SubjectExtractor::new(
                                db.clone(),
                                llm.clone(),
                                docs_root.clone(),
                                None,
                            );
                            let count = extractor.count_pending_docs().await.unwrap_or(0);
                            corpus_pending.push(count);
                            extractors.push(extractor);
                        }

                        // Phase 2: Fair budget allocation via shared function.
                        let allocated =
                            crate::kg::budget::allocate_fair_budget(&corpus_pending, budget);

                        // Phase 3: Execute extractors with per-corpus budgets.
                        let mut per_corpus_extracted: std::collections::BTreeMap<String, u32> =
                            std::collections::BTreeMap::new();
                        let mut total_extracted: usize = 0;
                        let mut total_entities: usize = 0;
                        let mut total_relationships: usize = 0;
                        let mut total_failed: usize = 0;
                        let mut total_duration_ms: u64 = 0;

                        for (idx, (extractor, per_budget)) in
                            extractors.into_iter().zip(allocated.iter()).enumerate()
                        {
                            if *per_budget == 0 {
                                continue;
                            }
                            match extractor.extract_pending(*per_budget).await {
                                Ok(stats) => {
                                    let corpus_key = corpora_clone[idx].display().to_string();
                                    per_corpus_extracted
                                        .insert(corpus_key, stats.docs_extracted as u32);
                                    total_extracted += stats.docs_extracted;
                                    total_entities += stats.total_entities;
                                    total_relationships += stats.total_relationships;
                                    total_failed += stats.docs_failed;
                                    total_duration_ms += stats.duration_ms;
                                }
                                Err(e) => warn!(
                                    error = %e,
                                    agent_id = %agent_name_clone,
                                    corpus_index = idx,
                                    "subject extraction failed for corpus; entities may be stale until next restart"
                                ),
                            }
                        }

                        if total_extracted > 0 || total_failed > 0 {
                            info!(
                                event = "subject_extraction_ready",
                                agent_id = %agent_name_clone,
                                corpus_count = corpus_count,
                                per_corpus_extracted = %serde_json::to_string(&per_corpus_extracted).unwrap_or_default(),
                                total_docs_extracted = total_extracted,
                                total_docs_failed = total_failed,
                                total_entities = total_entities,
                                total_relationships = total_relationships,
                                total_duration_ms = total_duration_ms,
                                "subject extraction complete"
                            );
                        }
                    });
                    tokio::spawn(async move {
                        match handle.await {
                            Ok(()) => {}
                            Err(e) if e.is_panic() => {
                                let payload = e.into_panic();
                                let msg = payload
                                    .downcast_ref::<&str>()
                                    .map(|s| (*s).to_string())
                                    .or_else(|| payload.downcast_ref::<String>().cloned())
                                    .unwrap_or_else(|| "<non-string panic>".to_string());
                                error!(
                                    panic_message = %msg,
                                    agent_id = %extraction_agent,
                                    event = "extraction_panicked",
                                    "subject extraction task panicked"
                                );
                            }
                            Err(e) if e.is_cancelled() => {
                                debug!(
                                    agent_id = %extraction_agent,
                                    event = "extraction_cancelled",
                                    "subject extraction task was cancelled"
                                );
                            }
                            Err(e) => warn!(
                                error = %e,
                                agent_id = %extraction_agent,
                                event = "extraction_join_error",
                                "subject extraction task join error"
                            ),
                        }
                    });
                }
            }
            None => {
                info!(
                    event = "extraction_disabled",
                    reason = "no extraction model configured",
                    "subject extraction disabled — set MIKA_KG_EXTRACTION_MODEL or MIKA_KG_INGESTION_MODEL to enable"
                );
            }
        }

        // Entity resolution: resolve pending subject entities to domain graph
        // nodes (#691). Runs after extraction to catch both newly-extracted
        // entities and previously-pending ones. Spawns one background task per
        // agent. Resolution LLM is optional — without it, exact-match-only mode.
        {
            let resolution_llm = match settings.make_kg_resolution_provider() {
                Some(Ok(llm)) => {
                    // #757 R4: advise when resolution resolves to Anthropic.
                    if llm.provider_name().eq_ignore_ascii_case("anthropic") {
                        warn!(
                            event = "kg_anthropic_provider",
                            scope = "resolution",
                            provider = "anthropic",
                            model = %llm.model_name(),
                            "KG resolution is using Anthropic — consider \
                             MIKA_KG_RESOLUTION_MODEL=openrouter/<model> for cost-sensitive deployments."
                        );
                    }
                    Some(llm)
                }
                Some(Err(e)) => {
                    warn!(
                        error = %e,
                        event = "resolution_llm_disabled",
                        "failed to create KG resolution provider — exact-match-only mode"
                    );
                    None
                }
                None => None,
            };

            // mika#1833 — le budget en vigueur est DIT, une fois par agent et
            // par démarrage, sur **toutes** les branches y compris saine.
            //
            // Doctrine mika#2293, citée parce qu'elle décrit ce ticket mot
            // pour mot : *un réglage qu'on ne peut pas observer n'est pas un
            // réglage, c'est un espoir.* `MIKA_KG_BATCH_BUDGET=0` était en
            // vigueur sur l'hôte depuis deux mois sans qu'aucune ligne ne le
            // dise, et c'est ce qui a fait chercher la cause dans le graphe de
            // domaine plutôt que dans la configuration.
            //
            // La boucle est **distincte** de celle du spawn ci-dessous, et
            // délibérément **sans** son `continue` sur `KgAgentConfig::Disabled` :
            // un agent dont le KG est coupé est précisément celui dont
            // l'opérateur se demande pourquoi il ne tique pas. C'est la
            // question §1.6 du plan — pourquoi `mika` tique encore et pas les
            // quatre autres — et `kg_enabled` la tranche en une ligne.
            //
            // **Son absence signifie « binaire antérieur au correctif »**
            // (classe mika#2340), jamais « tout va bien ».
            for entry in agents.iter() {
                let agent_name = entry.key();
                let agent_state = entry.value();
                let kg_enabled = matches!(agent_state.kg_config, KgAgentConfig::Enabled { .. });
                let armed = kg_enabled && !crate::kg::budget::phase_is_disabled(kg_batch_budget);
                info!(
                    agent_id = agent_name.as_str(),
                    budget = kg_batch_budget,
                    // `config` ⇒ quelqu'un l'a posé, la cause est la
                    // configuration ; `default` ⇒ c'est le défaut 500, et la
                    // cause est ailleurs. Deux remèdes opposés.
                    budget_source = if settings.kg_batch_budget.is_some() {
                        "config"
                    } else {
                        "default"
                    },
                    kg_enabled,
                    resolution_armed = armed,
                    extraction_armed = armed && extraction_llm_for_tick.is_some(),
                    resolution_model_configured = resolution_llm.is_some(),
                    event = "kg_budget_resolved",
                );
            }

            for entry in agents.iter() {
                let agent_name = entry.key();
                let agent_state = entry.value();
                let KgAgentConfig::Enabled { ref corpora } = agent_state.kg_config else {
                    info!(
                        agent = agent_name.as_str(),
                        event = "resolution_disabled",
                        reason = ?agent_state.kg_config,
                        "KG entity resolution disabled"
                    );
                    continue;
                };

                // Gather all docs_root_hash values for this agent's corpora (#798).
                let hashes: Vec<String> =
                    corpora.iter().map(|c| c.docs_root_hash.clone()).collect();

                let db = agent_state.db.clone();
                let llm = resolution_llm.clone();
                let agent_name_clone = agent_name.clone();
                let budget = kg_batch_budget;

                let resolution_agent = agent_name_clone.clone();
                let handle = tokio::spawn(async move {
                    // Small delay to let extraction tasks commit first.
                    tokio::time::sleep(std::time::Duration::from_secs(2)).await;

                    let resolver = crate::kg::entity_resolver::SubjectEntityResolver::new(
                        db, llm, hashes, None,
                    );
                    match resolver.resolve_pending(budget).await {
                        Ok(stats) => {
                            if stats.matched_exact > 0 || stats.matched_llm > 0 || stats.errors > 0
                            {
                                info!(
                                    event = "entity_resolution_ready",
                                    agent_id = %agent_name_clone,
                                    matched_exact = stats.matched_exact,
                                    matched_llm = stats.matched_llm,
                                    no_match = stats.no_match,
                                    skipped_discovered = stats.skipped_discovered,
                                    skipped_no_llm = stats.skipped_no_llm,
                                    errors = stats.errors,
                                    duration_ms = stats.duration_ms,
                                    "entity resolution complete"
                                );
                            }
                        }
                        Err(e) => warn!(
                            error = %e,
                            agent_id = %agent_name_clone,
                            "entity resolution failed; resolutions may be stale until next restart"
                        ),
                    }
                });
                tokio::spawn(async move {
                    match handle.await {
                        Ok(()) => {}
                        Err(e) if e.is_panic() => {
                            let payload = e.into_panic();
                            let msg = payload
                                .downcast_ref::<&str>()
                                .map(|s| (*s).to_string())
                                .or_else(|| payload.downcast_ref::<String>().cloned())
                                .unwrap_or_else(|| "<non-string panic>".to_string());
                            error!(
                                panic_message = %msg,
                                agent_id = %resolution_agent,
                                event = "resolution_panicked",
                                "entity resolution task panicked"
                            );
                        }
                        Err(e) if e.is_cancelled() => {
                            debug!(
                                agent_id = %resolution_agent,
                                event = "resolution_cancelled",
                                "entity resolution task was cancelled"
                            );
                        }
                        Err(e) => warn!(
                            error = %e,
                            agent_id = %resolution_agent,
                            event = "resolution_join_error",
                            "entity resolution task join error"
                        ),
                    }
                });

                // Periodic extraction + resolution tick (#906, #1052): drains
                // both extraction and Stage-2 resolution backlogs every 30 min
                // at the existing budget, decoupling drain rate from restart
                // cadence. The startup spawn above handles the immediate
                // post-restart drain; this tick handles steady-state.
                let kg_tick_handle = crate::kg::resolver_tick::spawn_resolver_tick_task(
                    agent_name.clone(),
                    agent_state.db.clone(),
                    extraction_llm_for_tick.clone(),
                    resolution_llm.clone(),
                    &agent_state.kg_config,
                    kg_batch_budget,
                    // mika#1833 — d'où le tick lit sa sentinelle d'arrêt à
                    // chaud (`auto_pull_stop::KG_TICK_SCAN`).
                    global_home.clone(),
                    None, // default 30-min interval
                    kg_shutdown_token.child_token(),
                );
                kg_tick_handles.push(kg_tick_handle);
            }
        }
    }

    // Parent cancellation token for the per-agent webhook drain workers
    // (mika#1870). Sibling to `kg_shutdown_token`; cancelled at shutdown below.
    let webhook_queue_shutdown = CancellationToken::new();

    // Parent cancellation token for the mika-manager cadence loop (Phase 1
    // follow-up to PR#1932). Sibling to `kg_shutdown_token` and
    // `webhook_queue_shutdown`; cancelled at shutdown below. The spawn is
    // env-gated on `MIKA_MANAGER_TARGET_MILESTONE` — unset → no spawn.
    let manager_shutdown_token = CancellationToken::new();

    // mika#2958 vol 2b — le rail du geste de groom se résout **ici**, parce que
    // c'est ici que le jeton interne est en portée : `/a2a/{agent}` n'accepte
    // que `MIKA_INTERNAL_TOKEN` (`auth::require_internal_token`), donc le rail
    // n'a pas de variable de jeton à lui et ne doit pas en avoir une seconde.
    // Hors du `match` ci-dessous, parce que la résolution n'a rien à voir avec
    // `manager_config_from_env` : elle appartient au jeton, pas à la cible.
    // `None` est l'état nominal — `MIKA_MANAGER_GROOM_URL` absente ⇒ rail
    // désarmé, le cycle dit `no_sender`, et mika-spirit démarre comme il démarre
    // sans `liveness_sink`. La sonde `manager_groom_rail_resolved` dit laquelle
    // des trois issues a eu lieu.
    let groom_sender = crate::milestone_manager::resolve_groom_rail(Some(
        internal_token.expose_secret(),
    ))
    .map(|s| std::sync::Arc::new(s) as std::sync::Arc<dyn crate::milestone_manager::GroomSender>);

    // mika#1968 AC5: `manager_config_from_env` now takes `&Settings` + optional
    // `GitHubApp` and routes token acquisition through `Settings::resolve_github_token`
    // (PAT first, App fallback). `global_github_app` is constructed above at this
    // scope; pass it as `Option<&_>` so the App installation-token fallback fires
    // when `MIKA_GITHUB_TOKEN` is unset in the daemon env.
    // mika#1968 AC6: `spawn_manager_cycle_task` now returns `Option<JoinHandle>` —
    // the guard rejects duplicate calls within the same process.
    let manager_handle: Option<tokio::task::JoinHandle<()>> =
        match crate::milestone_manager::manager_config_from_env(
            settings,
            global_github_app.as_deref(),
        )
        .await
        {
            // mika#2013: the loop now re-resolves the GitHub token before every
            // cycle via this resolver, instead of reusing the value frozen at
            // spawn. Without it an App installation token (~1h TTL) left the
            // manager cycling 401 until the process restarted.
            Ok(Some(cfg)) => crate::milestone_manager::spawn_manager_cycle_task(
                cfg,
                manager_shutdown_token.child_token(),
                std::sync::Arc::new(crate::milestone_manager::SettingsTokenResolver::new(
                    settings.clone(),
                    global_github_app.clone(),
                )),
                // mika#1949 U3 — auth-boundary ledger. Scoped to the default
                // agent's database because `audit_events.agent_id` is a foreign
                // key into `agents`, and the manager cadence is a process-level
                // task with no agent of its own. `None` when the default agent
                // is somehow absent: a missing ledger must never stop the
                // cadence from running.
                agents.get(&default_agent).map(|entry| {
                    std::sync::Arc::new(crate::auth_boundary_ledger::DbAuthBoundaryLedger::new(
                        entry.value().db.clone(),
                    ))
                        as std::sync::Arc<dyn crate::auth_boundary_ledger::AuthBoundaryLedger>
                }),
                // mika#1990 — le canal du battement de vivacité. Le sink est
                // toujours construit ; c'est `MIKA_MANAGER_LIVENESS_URL` qui
                // décide s'il est appelé, donc rien n'est posté tant que
                // l'opérateur n'a pas déclaré l'endpoint.
                std::sync::Arc::new(crate::milestone_manager::HttpLivenessSink::new()),
                // mika#2698 vol 1 — d'où viennent les vols terminés à évaluer.
                //
                // `agents.get(&default_agent)` fournit une **connexion**, et
                // rien d'autre : le conteneur n'a qu'une base
                // (`home::container_db_path`), et depuis mika#2792 la requête ne
                // filtre plus sur l'`agent_id` que ce handle porte — son lecteur
                // est `list_finished_implement_flights_in_container`, dont le nom
                // dit le scope. Ce commentaire affirmait l'inverse, et c'est
                // l'affirmation qui portait le défaut : sur gentux l'agent par
                // défaut est `mika-test`, les vols d'implement sont des tâches de
                // `mika-dev`, donc la source interrogeait un agent sans aucun vol
                // et rendait zéro ligne — quarante-trois vols en quatre jours,
                // aucun verdict, un vide indiscernable de « aucun vol terminé ».
                // Le périmètre de lecture, c'est `issue_urls` : les sous-tickets
                // du milestone que le manager surveille déjà.
                //
                // `None` quand l'agent par défaut est absent — une source
                // manquante rend un rapport sans la section, jamais un cycle
                // mort. Lecture seule : aucune autorité d'écriture ne passe par
                // ce paramètre.
                agents.get(&default_agent).map(|entry| {
                    std::sync::Arc::new(crate::flight_source::DbFlightSource::new(
                        entry.value().db.clone(),
                    ))
                        as std::sync::Arc<dyn crate::milestone_manager::FlightSource>
                }),
                // mika#2922 vol 1 — où chaque verdict est inscrit.
                //
                // Même handle, et la même raison qu'au-dessus : le conteneur n'a
                // qu'une base. L'`agent_id` que ce handle porte **est** celui
                // sous lequel la ligne d'audit sera écrite, parce que
                // `AsyncDatabase::log_audit_event` clone son propre `agent_id`
                // et ne l'accepte pas en paramètre — le périmètre par agent est
                // donc structurel, non déclaré. C'est délibérément le même
                // `agent_id` que celui de la source de vols, pour que le vol 2
                // relise sous la clé où le vol 1 a écrit.
                //
                // `None` quand l'agent par défaut est absent — aucune ligne
                // inscrite, un cycle intact, la sonde sur sa branche `unwired`.
                // Lecture et écriture cantonnées à `audit_events` : aucune
                // autorité sur la forge ne passe par ce paramètre.
                agents.get(&default_agent).map(|entry| {
                    std::sync::Arc::new(crate::flight_verdict_ledger::DbFlightVerdictLedger::new(
                        entry.value().db.clone(),
                    ))
                        as std::sync::Arc<dyn crate::flight_verdict_ledger::FlightVerdictLedger>
                }),
                // mika#2958 vol 2b — par quoi part le geste de groom. Résolu
                // au-dessus, hors du `match`, parce que la résolution n'a rien à
                // voir avec `manager_config_from_env` : elle appartient au jeton,
                // pas à la cible du manager.
                groom_sender,
                // mika#2958 vol 2d — par quoi le cycle voit qu'un groom est déjà
                // en vol. Construite **ici** et pas dans `spawn.rs`, pour la même
                // raison que les deux sources ci-dessus : elle tient un handle de
                // base, que ni ce site d'appel ni `ManagerConfig` ne portent.
                //
                // Le périmètre de lecture est le **conteneur**, pas l'agent : la
                // méthode est `list_groom_dispatches_in_container`, dont le nom dit
                // le scope (mika#2792). C'est la direction qu'il faut : le groom que
                // le manager ne doit pas relancer est une tâche de `mika-dev`, et
                // l'agent par défaut n'est pas forcément celui-là — une lecture
                // agent-scopée rendrait zéro ligne et ferait repartir un groom déjà
                // en vol, exactement le défaut que le `DbFlightSource` ci-dessus a
                // payé une fois.
                //
                // `None` quand l'agent par défaut est absent — le geste dit alors
                // `no_in_flight_source` et ne déclenche rien, jamais un groom sur la
                // foi d'un vide qu'il n'a pas mesuré. Lecture seule : la source lit
                // `tasks`, et aucune autorité d'écriture ne passe par ce paramètre.
                agents.get(&default_agent).map(|entry| {
                    std::sync::Arc::new(crate::groom_in_flight::DbGroomInFlightSource::new(
                        entry.value().db.clone(),
                    ))
                        as std::sync::Arc<dyn crate::milestone_manager::GroomInFlightSource>
                }),
            ),
            Ok(None) => {
                info!(
                    target: "mika::milestone_manager",
                    event = "manager_cadence_disabled",
                    "mika-manager cadence disabled — MIKA_MANAGER_TARGET_MILESTONE unset"
                );
                None
            }
            Err(e) => {
                tracing::error!(
                    target: "mika::milestone_manager",
                    event = "manager_cadence_config_invalid",
                    error = %e,
                    "mika-manager cadence config invalid — spawn skipped, startup continues"
                );
                None
            }
        };

    // mika#1758: per-process task-event broadcast channel. Constructed once
    // here (before AppState so we can hand the same handle to both AppState
    // and every agent's AsyncDatabase). Attached to each agent's
    // AsyncDatabase immediately below so all task-lifecycle transitions
    // (dispatcher, engine, tools, handlers — every caller of the
    // AsyncDatabase wrappers) fire frames on the wire.
    let task_events_channel = Arc::new(tasks_stream::TaskEventsChannel::new());
    for entry in agents.iter() {
        entry
            .value()
            .db
            .set_task_events_channel(task_events_channel.clone());
    }

    let state = AppState {
        agents: Arc::new(agents),
        default_agent,
        tools: tool_registry,
        ready: ready.clone(),
        internal_token,
        dashboard_token,
        gateway_url,
        startup_time: std::time::Instant::now(),
        http_client,
        brave_api_key: settings
            .brave_api_key
            .as_ref()
            .map(|s| s.expose_secret().to_string()),
        github_token: settings.agent_github_token().map(String::from),
        github_app: global_github_app.clone(),
        global_home_dir: global_home.to_path_buf(),
        settings: settings.clone(),
        dashboard_db,
        investigation_lock: Arc::new(tokio::sync::Mutex::new(())),
        investigation_tools: Arc::new(tokio::sync::OnceCell::new()),
        dashboard_enabled: Arc::new(AtomicBool::new(settings.dashboard_enabled)),
        a2a_broadcasters: Arc::new(dashmap::DashMap::new()),
        pr_reviews_posted,
        rate_limit_audit_last: Arc::new(dashmap::DashMap::new()),
        webhook_queue_audit_last: Arc::new(dashmap::DashMap::new()),
        a2a_queue_audit_last: Arc::new(dashmap::DashMap::new()),
        webhook_queue_shutdown: webhook_queue_shutdown.clone(),
        // Jeton d'ENFANT, et non un quatrième frère (mika#3194 AC1) : la
        // propagation parent → enfant fait que le `kg_shutdown_token.cancel()`
        // de la closure de `with_graceful_shutdown` ci-dessous annule les flux
        // SSE sans qu'une ligne y soit ajoutée. L'ordre de naissance le permet —
        // `kg_shutdown_token` naît bien avant cet `AppState`.
        sse_shutdown: kg_shutdown_token.child_token(),
        permissions_channel: Arc::new(permissions_stream::PermissionsChannel::new()),
        task_events_channel,
        team_launcher: Arc::new(state::SpiritTeamLauncher {
            global_home_dir: global_home.to_path_buf(),
            settings: settings.clone(),
            github_app: global_github_app,
        }),
    };

    let app = build_router(state.clone());

    let port = settings.spirit_port;
    let listener = TcpListener::bind(("0.0.0.0", port)).await?;
    info!(port, "mika-spirit listening");

    ready.store(true, Ordering::Release);

    // Cancel orphan recurring tasks for agents no longer on disk (mika#1436).
    // Runs against the startup-time agent set before per-agent recurring-task setup.
    // #1399's lazy-insert path runs later and adds tasks via ensure_recurring_task
    // when the agent is first exercised — no conflict.
    {
        let known_agent_ids: Vec<String> = state.agents.iter().map(|e| e.key().clone()).collect();
        if !known_agent_ids.is_empty() {
            let db = state.dashboard_db.clone();
            match db
                .with_db(move |db| db.cancel_orphan_recurring_tasks(&known_agent_ids))
                .await
            {
                Ok(orphans) if !orphans.is_empty() => {
                    let agent_ids: Vec<&str> = orphans.iter().map(|(_, a)| a.as_str()).collect();
                    info!(
                        count = orphans.len(),
                        agent_ids = ?agent_ids,
                        "cancelled orphan recurring tasks for agents no longer on disk"
                    );
                }
                Ok(_) => {} // no orphans, no log noise
                Err(e) => warn!(error = %e, "orphan recurring task sweep failed"),
            }
        } else {
            warn!(
                "startup-time agent set is empty; skipping orphan recurring task sweep as safety measure"
            );
        }
    }

    // Start task engines for all agents:
    // 1. Register recurring tasks (heartbeat, reflection) if missing
    // 2. Run startup recovery (expire/recover in_progress, load heap)
    // 3. Spawn 1-second tick loop — collect JoinHandle for shutdown abort
    // 4. Spawn background cleanup (pruning, compaction, backfill) as a fire-and-forget task
    let mut tick_handles: Vec<tokio::task::JoinHandle<()>> = Vec::new();
    let mut total_tasks_loaded: usize = 0;

    // Snapshot (name, state) before the awaits below so the DashMap shard
    // locks are released before any .await runs (clippy::await_holding, #1724).
    // Startup-only path — DashMap is not mutated concurrently here.
    let task_engine_entries: Vec<(String, Arc<AgentState>)> = state
        .agents
        .iter()
        .map(|r| (r.key().clone(), r.value().clone()))
        .collect();
    for (name, agent_state) in &task_engine_entries {
        let engine = agent_state.task_engine.clone();
        let db = agent_state.db.clone();
        let agent_name = name.clone();

        // Register recurring built-in tasks
        if task_engine::heartbeat_enabled_for_agent(&agent_state.home_dir).await {
            task_engine::ensure_recurring_task(
                &db,
                &agent_state.home_dir,
                "heartbeat",
                HEARTBEAT_CRON,
                r#"{"trigger":"heartbeat"}"#,
            )
            .await;
        } else if let Err(e) = db.cancel_recurring_task_by_label("heartbeat").await {
            warn!(agent = %agent_name, error = %e, "failed to cancel stale heartbeat task");
        }
        if let Some(cron) = task_engine::reflection_cron_for_agent(&agent_state.home_dir, &db).await
        {
            task_engine::ensure_recurring_task(
                &db,
                &agent_state.home_dir,
                "reflection",
                &cron,
                r#"{"trigger":"reflection"}"#,
            )
            .await;
        } else if let Err(e) = db.cancel_recurring_task_by_label("reflection").await {
            warn!(agent = %agent_name, error = %e, "failed to cancel stale reflection task");
        }

        // Register auto-pull recurring task for mika-dev only (mika#1363, AC4).
        if name == "mika-dev" {
            if std::env::var("MIKA_DEV_AUTO_PULL")
                .map(|v| v == "0")
                .unwrap_or(false)
            {
                info!(agent = %name, "auto_pull disabled via MIKA_DEV_AUTO_PULL=0");
                // Cancel any existing auto_pull task if the feature was just disabled
                if let Err(e) = db.cancel_recurring_task_by_label("auto_pull_groomed").await {
                    warn!(agent = %name, error = %e, "failed to cancel stale auto_pull_groomed task");
                }
            } else {
                task_engine::ensure_recurring_task(
                    &db,
                    &agent_state.home_dir,
                    "auto_pull_groomed",
                    AUTO_PULL_CRON,
                    r#"{"trigger":"auto_pull_groomed"}"#,
                )
                .await;
            }
        }

        // Register wip-rescue auto-resume scan for mika-dev only (mika#1852).
        // Same env-gated shape as auto_pull: MIKA_DEV_WIP_RESCUE=0 disables it.
        if name == "mika-dev" {
            if std::env::var("MIKA_DEV_WIP_RESCUE")
                .map(|v| v == "0")
                .unwrap_or(false)
            {
                info!(agent = %name, "wip_rescue disabled via MIKA_DEV_WIP_RESCUE=0");
                if let Err(e) = db.cancel_recurring_task_by_label("wip_rescue").await {
                    warn!(agent = %name, error = %e, "failed to cancel stale wip_rescue task");
                }
            } else {
                task_engine::ensure_recurring_task(
                    &db,
                    &agent_state.home_dir,
                    "wip_rescue",
                    WIP_RESCUE_CRON,
                    r#"{"trigger":"wip_rescue"}"#,
                )
                .await;
            }
        }

        // Register the QA-review reconciliation scan for mika-dev only
        // (mika#2334). Same env-gated shape as auto_pull / wip_rescue:
        // MIKA_QA_REVIEW_RECONCILE=0 disables it.
        //
        // The name deliberately drops the `MIKA_DEV_` prefix its two neighbours
        // carry: this scan owns four sibling knobs
        // (`MIKA_QA_REVIEW_RECONCILE_MIN_AGE_SECS` and friends) read inside
        // `qa_review_reconcile`, which has no notion of which agent runs it, and
        // one prefix for the family beats a kill-switch spelled unlike the knobs
        // it governs. Carried by mika-dev today; that is a wiring fact here, not
        // a property of the variable.
        if name == "mika-dev" {
            if std::env::var("MIKA_QA_REVIEW_RECONCILE")
                .map(|v| v == "0")
                .unwrap_or(false)
            {
                info!(agent = %name, "qa_review_reconcile disabled via MIKA_QA_REVIEW_RECONCILE=0");
                if let Err(e) = db
                    .cancel_recurring_task_by_label("qa_review_reconcile")
                    .await
                {
                    warn!(agent = %name, error = %e, "failed to cancel stale qa_review_reconcile task");
                }
            } else {
                task_engine::ensure_recurring_task(
                    &db,
                    &agent_state.home_dir,
                    "qa_review_reconcile",
                    QA_REVIEW_RECONCILE_CRON,
                    r#"{"trigger":"qa_review_reconcile"}"#,
                )
                .await;
            }
        }

        // Register the terminal-worktree reaper for mika-dev only (mika#2420).
        // Same env-gated shape as its three neighbours: MIKA_WORKTREE_REAP=0
        // disables it.
        //
        // The knob **cancels** the row rather than merely skipping its
        // registration: otherwise a row posted by an earlier startup would
        // outlive the disarm — the exact defect mika#2271 had to repair. It is a
        // *startup* lever; the hot one is the sentinel file named by
        // `auto_pull_stop::WORKTREE_REAP_SCAN` (that module is its sole reader,
        // and its structural guard refuses a second occurrence of the literal
        // anywhere under `src/`), and the third is
        // `MIKA_WORKTREE_REAP_DISPOSITION=observe`. Three levers, three scopes,
        // none redundant.
        if name == "mika-dev" {
            if std::env::var("MIKA_WORKTREE_REAP")
                .map(|v| v == "0")
                .unwrap_or(false)
            {
                info!(agent = %name, "worktree_reap disabled via MIKA_WORKTREE_REAP=0");
                if let Err(e) = db.cancel_recurring_task_by_label("worktree_reap").await {
                    warn!(agent = %name, error = %e, "failed to cancel stale worktree_reap task");
                }
            } else {
                task_engine::ensure_recurring_task(
                    &db,
                    &agent_state.home_dir,
                    "worktree_reap",
                    WORKTREE_REAP_CRON,
                    r#"{"trigger":"worktree_reap"}"#,
                )
                .await;
            }
        }

        // Register curator review recurring task (mika#1584).
        {
            let identity = crate::prompt::load_identity_async(&agent_state.home_dir).await;
            let curator_cron = identity
                .curator
                .as_ref()
                .and_then(|c| c.interval_hours)
                .map(|h| format!("0 0 */{h} * * *"))
                .unwrap_or_else(|| CURATOR_REVIEW_CRON.to_string());
            task_engine::ensure_recurring_task(
                &db,
                &agent_state.home_dir,
                "curator_review",
                &curator_cron,
                r#"{"trigger":"curator_review"}"#,
            )
            .await;
        }

        // Startup recovery (expire timed-out tasks, mark orphaned in_progress as failed, load heap)
        {
            let mut eng = engine.lock().await;
            match eng.startup_recovery().await {
                Ok((loaded, _queue_len)) => {
                    total_tasks_loaded += loaded;
                }
                Err(e) => {
                    warn!(agent = %agent_name, error = %e, "task engine startup recovery failed");
                }
            }
        }

        // Prune completed tasks older than 30 days to prevent unbounded DB growth
        task_engine::prune_old_tasks(&db).await;

        // Grab wedge-watchdog heartbeat handle BEFORE spawning tick loop
        // (mika#1850). Cheap Arc clone; must be captured pre-spawn so both
        // the tick loop and the watchdog reference the same underlying atom.
        let heartbeat = {
            let eng = engine.lock().await;
            eng.heartbeat()
        };

        // Spawn tick loop and retain the handle so we can abort it on shutdown
        let handle = TaskEngine::spawn_tick_loop(engine);
        tick_handles.push(handle);

        // Spawn engine wedge watchdog (mika#1850). Runs on its own tokio task
        // so a wedge in the tick loop cannot silence the alerter. Alert-only
        // per Vincent RT#003 (no auto-restart). Shares kg_shutdown_token for
        // graceful shutdown coherence — same lifecycle as the KG ticks.
        let watchdog_threshold = task_engine::liveness::wedge_threshold_secs();
        let watchdog_handle = task_engine::liveness::spawn_engine_wedge_watchdog(
            heartbeat,
            watchdog_threshold,
            Some(agent_state.db.clone()),
            kg_shutdown_token.child_token(),
        );
        tick_handles.push(watchdog_handle);

        // Spawn the per-agent webhook drain worker (mika#1870 AC4). Sole consumer
        // of the agent's bounded queue. Cancelled via the shared parent token at
        // shutdown; also abort-tracked in tick_handles as belt-and-suspenders.
        let drain_handle = handlers::spawn_webhook_drain_worker(
            state.clone(),
            agent_state.clone(),
            webhook_queue_shutdown.child_token(),
        );
        tick_handles.push(drain_handle);

        // Background cleanup runs concurrently — fire and forget
        tokio::spawn(startup_cleanup(db, agent_state.embedding_client.clone()));
    }

    let agent_count = state.agents.len();
    info!(
        total = total_tasks_loaded,
        agents = agent_count,
        "tasks loaded"
    );

    if is_pretty {
        mika_common::logging::print_ready();
    } else {
        info!("server ready");
    }

    // Serve with graceful shutdown; cancel KG tasks cooperatively first (#802),
    // then abort all remaining tick loops.
    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            shutdown_signal().await;
            // Signal KG background tasks to stop cooperatively. They check
            // this between iterations and between per-entity LLM calls,
            // so worst-case latency is one LLM call (~1-2s).
            //
            // Ce `cancel()` annule AUSSI, par propagation parent → enfant,
            // l'`AppState.sse_shutdown` qui termine tous les flux SSE
            // (mika#3194 AC1). Aucune ligne n'est à ajouter ici pour cela, et
            // c'est le but : un quatrième jeton frère aurait été un quatrième
            // endroit où l'oublier. Sans cette terminaison, un client qui garde
            // un flux ouvert — les cinq TUI de la boucle le font en permanence —
            // retient `axum::serve`, qui attend la fin de chaque connexion.
            kg_shutdown_token.cancel();
            // Cancel the webhook drain workers cooperatively (mika#1870); their
            // select! loops break on the next poll.
            webhook_queue_shutdown.cancel();
            // Cancel the mika-manager cadence loop (Phase 1 follow-up to
            // PR#1932). The select! loop exits within one poll interval; if
            // the task was never spawned (env-gate off), the cancel is a no-op.
            manager_shutdown_token.cancel();
            for handle in &tick_handles {
                handle.abort();
            }
            for handle in &kg_tick_handles {
                handle.abort();
            }
            if let Some(h) = manager_handle.as_ref() {
                h.abort();
            }
        })
        .await?;

    info!("server shut down cleanly");
    Ok(())
}

async fn shutdown_signal() {
    let ctrl_c = tokio::signal::ctrl_c();
    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .expect("failed to register SIGTERM handler");

    tokio::select! {
        _ = ctrl_c => info!("received Ctrl-C, shutting down..."),
        _ = sigterm.recv() => info!("received SIGTERM, shutting down..."),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::skills::SkillRegistry;
    use crate::task_engine::{TaskDispatcher, TaskEngine};
    use crate::test_utils::test_helpers::test_async_db;
    use axum::body::Body;
    use axum::http::{Request, StatusCode};
    use secrecy::SecretString;
    use tower::ServiceExt;

    fn test_settings() -> Settings {
        let tmp = tempfile::tempdir().unwrap();
        Settings::load(tmp.path()).unwrap()
    }

    fn test_task_engine(
        db: AsyncDatabase,
    ) -> (Arc<tokio::sync::Mutex<TaskEngine>>, Arc<TaskDispatcher>) {
        let llm = mika_common::llm::dummy_provider();
        let dispatcher = Arc::new(TaskDispatcher {
            tier: mika_common::home::AgentTier::Default,
            deployment: mika_common::home::Deployment::Unknown,
            db: db.clone(),
            llm,
            tools: Arc::new(tools::default_tools()),
            skills: Arc::new(SkillRegistry::empty()),
            message_sender: None,
            home_dir: std::path::PathBuf::from("/tmp/mika-test"),
            global_home_dir: std::path::PathBuf::from("/tmp/mika-test"),
            embedding_client: None,
            brave_api_key: None,
            github_token: None,
            gateway_url: None,
            internal_token: None,
            github_app: None,
            skills_dirty: Arc::new(AtomicBool::new(false)),
            agent_lock: None,
            cli_mode: false,
            settings: test_settings(),
            pr_reviews_posted: None,
            auto_pull_stop_armed: AtomicBool::new(false),
            worktree_reap_stop_armed: AtomicBool::new(false),
            proactive_budget_reported: std::sync::Mutex::new(None),
        });
        let engine = Arc::new(tokio::sync::Mutex::new(TaskEngine::new(
            db,
            dispatcher.clone(),
        )));
        (engine, dispatcher)
    }

    pub(super) fn test_state() -> AppState {
        test_state_with_settings(test_settings())
    }

    /// mika#1962 AC3 — a tier cached on `AgentState` at init survives an
    /// env-drift that happens mid-runtime.
    ///
    /// This is the defense-in-depth half of the fix. `server::tier_guard`
    /// refuses startup when disk and env disagree at boot; this cache is what
    /// guarantees an agent that *did* start cannot be flipped afterwards by a
    /// ConfigMap edit, a systemd drop-in change, or a `docker exec` that
    /// rewrites the process environment.
    ///
    /// The middle assertion is load-bearing: without it the test would pass
    /// even if the env never actually drifted, proving nothing.
    #[test]
    #[serial_test::serial]
    fn agent_state_tier_survives_env_drift() {
        use mika_common::home::AgentTier;

        // Safety: serialized against every other MIKA_AGENT_TIER test.
        unsafe { std::env::set_var("MIKA_AGENT_TIER", "family") };

        // Mirrors the single authorized `from_env()` read in `init_agent`.
        let state = test_state_with_settings_and_tier(test_settings(), AgentTier::from_env());
        let agent = state.agents.get("mika").expect("test agent must exist");
        assert_eq!(agent.tier, AgentTier::Family, "tier must be cached at init");

        // Env-drift mid-runtime — the restart-without-the-var / ConfigMap edit.
        unsafe { std::env::remove_var("MIKA_AGENT_TIER") };

        assert_eq!(
            AgentTier::from_env(),
            AgentTier::Default,
            "the env must actually have drifted, or this test proves nothing"
        );
        assert_eq!(
            agent.tier,
            AgentTier::Family,
            "cached tier must NOT follow the environment — a running family \
             being must not silently become an operator being"
        );
    }

    /// mika#2290 AC7 — the hosting fact is resolved **once**, at `init_agent`,
    /// and nowhere else in this crate.
    ///
    /// A source scan rather than a behavioural test, and for the reason that
    /// class of guard always exists: a second `Deployment::from_env()` added in
    /// `agent_loop/`, `teams/` or `task_engine/` would make no assertion fail.
    /// The loop would keep working, every existing test would stay green, and
    /// the only thing lost would be the mika#1962 property that a running
    /// agent's answer cannot be flipped by a mid-runtime ConfigMap edit.
    ///
    /// **No allowlist, deliberately** (Fire-Disposition D4): the population is
    /// empty at birth, and an allowlist born empty is a place to put the next
    /// violation. If a second production reader ever becomes genuinely
    /// necessary, the disposition is halt-and-surface — "does this need a second
    /// environment reader" is exactly the question mika#1962 settled once, and a
    /// line added to a list would make the answer invisible.
    #[test]
    fn mika2290_deployment_is_resolved_at_exactly_one_production_site() {
        let src_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let needle = "Deployment::from_env()";
        let mut hits: Vec<String> = Vec::new();

        fn walk(dir: &std::path::Path, needle: &str, hits: &mut Vec<String>) {
            for entry in std::fs::read_dir(dir).expect("src tree must be readable") {
                let path = entry.expect("dir entry must be readable").path();
                if path.is_dir() {
                    walk(&path, needle, hits);
                } else if path.extension().is_some_and(|e| e == "rs") {
                    let src = std::fs::read_to_string(&path).expect("source must be readable");
                    for (idx, line) in src.lines().enumerate() {
                        if line.contains(needle) {
                            hits.push(format!("{}:{}", path.display(), idx + 1));
                        }
                    }
                }
            }
        }
        walk(&src_root, needle, &mut hits);

        let offenders: Vec<&String> = hits
            .iter()
            .filter(|h| !h.contains("server/mod.rs"))
            .collect();
        assert!(
            offenders.is_empty(),
            "mika#2290 AC7: `Deployment::from_env()` must be read only at the \
             `server::init_agent` resolution site; found {offenders:?}. Thread \
             `AgentState.deployment` through the params structs instead — see \
             mika#1962 for why a per-turn read is the defect, not the fix."
        );
        assert!(
            !hits.is_empty(),
            "the guard must actually find the resolution site, or it is vacuous"
        );
    }

    /// Build a test `AppState` whose single "mika" agent carries the given
    /// per-agent `Settings`. Lets tests flip the mika#1870 webhook-queue
    /// kill-switch (`webhook_queue_enabled = Some(false)`) to exercise the legacy
    /// 429-reject path.
    fn test_state_with_settings(agent_settings: Settings) -> AppState {
        test_state_with_settings_and_tier(agent_settings, mika_common::home::AgentTier::Default)
    }

    /// Same as [`test_state_with_settings`] but lets the caller pin the agent's
    /// cached tier — used by the mika#1962 env-drift test, which must capture
    /// `AgentTier::from_env()` at construction the way `init_agent` does.
    fn test_state_with_settings_and_tier(
        agent_settings: Settings,
        tier: mika_common::home::AgentTier,
    ) -> AppState {
        test_state_full(
            agent_settings,
            tier,
            std::path::PathBuf::from("/tmp/mika-test"),
            mika_common::llm::ModelDriftCheck::NotApplicable,
        )
    }

    /// Same as [`test_state_with_settings_and_tier`] but lets the caller pin the
    /// agent's home directory — used by the mika#2457 freshness test, which must
    /// resolve the budget record from a home it can then mutate on disk — and
    /// the mika#2473 drift check the route serves beside the record.
    ///
    /// `model_drift` is a PARAMETER rather than something computed here on
    /// purpose: production establishes it in `init_agent` against a well-known
    /// agent's constant, and a test state named "mika" declares nothing. A helper
    /// that derived it would hand every caller the same `not_applicable` and the
    /// route test could never exercise the `drift` arm it exists to pin.
    fn test_state_full(
        agent_settings: Settings,
        tier: mika_common::home::AgentTier,
        home_dir: std::path::PathBuf,
        model_drift: mika_common::llm::ModelDriftCheck,
    ) -> AppState {
        let db = test_async_db();
        let dashboard_db = db.clone();
        let tools_reg = Arc::new(tools::default_tools());

        let agent_state = test_agent_state(
            db,
            agent_settings,
            tier,
            home_dir,
            model_drift,
            SkillRegistry::empty(),
        );

        let agents = dashmap::DashMap::new();
        agents.insert("mika".to_string(), Arc::new(agent_state));

        AppState {
            agents: Arc::new(agents),
            default_agent: "mika".to_string(),
            tools: tools_reg,
            ready: Arc::new(AtomicBool::new(false)),
            internal_token: SecretString::from("test-token-secret"),
            dashboard_token: None,
            gateway_url: "http://localhost:9999".to_string(),
            startup_time: std::time::Instant::now(),
            http_client: reqwest::Client::new(),
            brave_api_key: None,
            github_token: None,
            github_app: None,
            global_home_dir: std::path::PathBuf::from("/tmp/mika-test"),
            settings: test_settings(),
            dashboard_db,
            investigation_lock: Arc::new(tokio::sync::Mutex::new(())),
            investigation_tools: Arc::new(tokio::sync::OnceCell::new()),
            dashboard_enabled: Arc::new(AtomicBool::new(false)),
            a2a_broadcasters: Arc::new(dashmap::DashMap::new()),
            pr_reviews_posted: Arc::new(dashmap::DashMap::new()),
            rate_limit_audit_last: Arc::new(dashmap::DashMap::new()),
            webhook_queue_audit_last: Arc::new(dashmap::DashMap::new()),
            a2a_queue_audit_last: Arc::new(dashmap::DashMap::new()),
            webhook_queue_shutdown: CancellationToken::new(),
            // Un jeton racine ici, et non un enfant : un test de serveur n'a
            // pas de ticks KG à embarquer, et le test d'AC1 annule celui-ci
            // depuis la closure de son propre `with_graceful_shutdown` — ce qui
            // reproduit la propagation de la production sans la monter.
            sse_shutdown: CancellationToken::new(),
            permissions_channel: Arc::new(permissions_stream::PermissionsChannel::new()),
            task_events_channel: Arc::new(tasks_stream::TaskEventsChannel::new()),
            // La valeur de production (mika#1727 V4-a) : elle ne lance rien
            // faute d'équipe sur le disque, et les tests de `team_runs.rs`
            // mutent le champ pour y poser leur lanceur scripté.
            team_launcher: Arc::new(state::SpiritTeamLauncher {
                global_home_dir: std::path::PathBuf::from("/tmp/mika-test"),
                settings: test_settings(),
                github_app: None,
            }),
        }
    }

    /// The `AgentState` of a test state, in one place (mika#1727 V3c-1 D6).
    ///
    /// Extracted from [`test_state_full`] so a multi-agent state can carry more
    /// than one agent without recopying twenty-five fields — a second copy is a
    /// second thing to forget to update.
    ///
    /// The agent's **name is not a parameter**: `budget_record` stays resolved
    /// for `"mika"` the way it always was. The skills route does not read that
    /// field, and parameterizing it would add a seventh argument with no reader.
    /// A future multi-agent budget test is what opens it.
    fn test_agent_state(
        db: AsyncDatabase,
        agent_settings: Settings,
        tier: mika_common::home::AgentTier,
        home_dir: std::path::PathBuf,
        model_drift: mika_common::llm::ModelDriftCheck,
        skills: SkillRegistry,
    ) -> AgentState {
        let llm = mika_common::llm::dummy_provider();
        let skills_reg = Arc::new(skills);
        let skills_dirty = Arc::new(AtomicBool::new(false));
        let agent_lock = Arc::new(tokio::sync::Mutex::new(()));
        let (task_engine, dispatcher) = test_task_engine(db.clone());

        AgentState {
            tier,
            deployment: mika_common::home::Deployment::Unknown,
            db,
            skills: std::sync::Mutex::new(skills_reg),
            skills_dirty,
            skill_nudge: Arc::new(crate::agent_loop::skill_nudge::SkillNudgeState::default()),
            task_engine,
            dispatcher,
            agent_lock,
            a2a_wait_slots: Arc::new(tokio::sync::Semaphore::new(
                agent_settings.effective_a2a_queue_max_depth(),
            )),
            embedding_client: None,
            mcp_manager: None,
            settings: agent_settings,
            llm: llm.clone(),
            github_app: None,
            webhook_queue: Arc::new(tokio::sync::Mutex::new(Vec::new())),
            webhook_queue_v2: Arc::new(webhook_queue_v2::WebhookQueue::new(
                64,
                std::time::Duration::from_millis(100),
            )),
            sync_debounce: Arc::new(sync_debounce::SyncDebounce::default()),
            kg_config: crate::kg::config::KgAgentConfig::Disabled {
                reason: crate::kg::config::DisabledReason::OperatorOptOut,
            },
            canonical_session_id: None,
            // mika#2457 — resolved from the agent's home exactly as `init_agent`
            // does, so a test state carries a record with the same provenance
            // semantics as production rather than a hand-built fixture.
            budget_record: Arc::new(mika_common::llm::resolve_llm_budget_record(
                "mika", &home_dir, &home_dir,
            )),
            model_drift: Arc::new(model_drift),
            home_dir,
        }
    }

    pub(super) fn test_app(state: AppState) -> Router {
        build_router(state)
    }

    // --- mika#1727 V3c-1: `GET /api/v1/skills` serves a NAMED agent ------------
    //
    // On main the route served `state.agents.iter().next()` — the head of a
    // `DashMap`, whose iteration order is undefined — so "which agent's skills
    // am I reading?" had no answer. V3c-2 makes the TUI read this route, so the
    // answer has to be the one the caller asked for.

    /// The only skill-entry factory of this module (mika#1727 V3c-1 D6).
    ///
    /// The two override maps are populated **for every entry**, deliberately:
    /// `variants` is read back by the critère-4 test, and a `provider_overrides`
    /// left empty would make `variants.total` vacuous. `"openai"` carries a
    /// provider override and no model, so the response has a provider whose
    /// model count is `0` — the distinction the TUI already renders.
    fn test_skill_entry(
        name: &str,
        always_on: bool,
        keywords: &[&str],
        tool_names: &[&str],
    ) -> crate::skills::index::SkillEntry {
        use crate::skills::index::{ResolvedSkillTool, SkillEntry};
        use crate::skills::manifest::{
            Constraints, ProviderSkillFields, SkillInfo, SkillManifest, ToolHandler, Triggers,
        };
        use mika_common::claude::ToolDefinition;

        let variant_fields = ProviderSkillFields {
            timeout_secs: Some(99),
            max_prompt_size: None,
        };
        SkillEntry {
            manifest: SkillManifest {
                skill: SkillInfo {
                    name: name.to_string(),
                    description: format!("{name} description"),
                    version: "1.2.3".to_string(),
                    always_on,
                    timeout_secs: 45,
                    dependencies: vec![],
                    max_prompt_size: None,
                    data_grade: Default::default(),
                },
                triggers: Triggers {
                    keywords: keywords.iter().map(|k| k.to_string()).collect(),
                },
                llm: Default::default(),
                constraints: Constraints::default(),
                output: Default::default(),
                context: std::collections::HashMap::new(),
                variants: Default::default(),
            },
            dir: std::path::PathBuf::from(format!("/tmp/mika-test/skills/{name}")),
            keywords_lower: keywords.iter().map(|k| k.to_lowercase()).collect(),
            prompt_snippet: String::new(),
            skill_tools: tool_names
                .iter()
                .map(|tn| ResolvedSkillTool {
                    definition: ToolDefinition {
                        name: tn.to_string(),
                        description: format!("{tn} tool"),
                        input_schema: serde_json::json!({"type": "object"}),
                    },
                    handler: ToolHandler::Builtin {
                        function: tn.to_string(),
                    },
                    skill_dir: std::path::PathBuf::from(format!("/tmp/mika-test/skills/{name}")),
                })
                .collect(),
            enabled: true,
            has_override: true,
            provider_overrides: std::collections::HashMap::from([
                ("anthropic".to_string(), variant_fields.clone()),
                ("openai".to_string(), variant_fields.clone()),
            ]),
            prompt_sources: SkillEntry::empty_prompt_sources(),
            model_overrides: std::collections::HashMap::from([(
                "anthropic/sonnet".to_string(),
                variant_fields,
            )]),
        }
    }

    /// A registry whose single skill stayed **loaded** while carrying
    /// validation warnings — the state no `SkillRegistry` constructor produces.
    ///
    /// It needs a **real directory**, and that is not a convenience: the only
    /// producer of `validated_warnings` is `apply_load_safety_check`, which
    /// reads the disk. A [`test_skill_entry`] points at a `/tmp/mika-test` path
    /// that does not exist, so `validate_skill` answers `skill.toml not found`
    /// — a skip-worthy failure, which lands the skill in `skipped` and never in
    /// `validated_warnings`.
    ///
    /// The manifest below is shaped to warn **without** failing: `required_tools`
    /// names a tool absent from a `tools.json` that does not exist (warning), and
    /// neither `tools.json` nor `system_prompt.md` is written (warning: no-op
    /// skill). Its `keywords` deliberately does **not** carry the skill's own
    /// name — that one is a `Fail`, and the skill would be skipped instead.
    /// `always_on = false` is what keeps the `always_on=true` half of critère 1
    /// non-vacuous.
    ///
    /// The `TempDir` may die when this function returns: the registry is in
    /// memory and the route never re-reads the disk.
    fn test_registry_avertie() -> SkillRegistry {
        let tmp = tempfile::tempdir().expect("a temporary skills dir");
        let dir = tmp.path().join("avertie");
        std::fs::create_dir_all(&dir).expect("the skill dir");
        std::fs::write(
            dir.join("skill.toml"),
            r#"[skill]
name = "avertie"
description = "Skill chargee avec un avertissement de validation"
always_on = false

[triggers]
keywords = ["registre"]

[constraints]
required_tools = ["outil_absent"]
"#,
        )
        .expect("the skill manifest");

        let mut registry = SkillRegistry::from_dir(tmp.path());
        registry.apply_load_safety_check();
        registry
    }

    /// A state with four agents carrying **distinct** registries, built on top
    /// of [`test_state`] rather than recopying the `AppState` literal (D6).
    ///
    /// The `"mika"` agent of `test_state` survives with an **empty** registry,
    /// and that is a benefit: it keeps the critère-1 test non-vacuous even if
    /// the `DashMap` happened to put `"mika"` at its head.
    ///
    /// `skills-skipped` exists because no public constructor combines entries
    /// and skipped skills (écart É1), and `skipped` has to be served non-empty
    /// somewhere.
    fn test_state_skills_multi() -> AppState {
        use crate::skills::index::SkippedSkill;

        let mut state = test_state();
        let home = std::path::PathBuf::from("/tmp/mika-test");
        let tier = mika_common::home::AgentTier::Default;

        let agents: [(&str, SkillRegistry); 4] = [
            (
                "skills-a",
                SkillRegistry::from_test_entries(vec![
                    test_skill_entry("alpha-always", true, &["alpha"], &["alpha_tool"]),
                    test_skill_entry("alpha-on-demand", false, &["alpha", "second"], &[]),
                ]),
            ),
            (
                "skills-b",
                SkillRegistry::from_test_entries(vec![test_skill_entry(
                    "beta-only",
                    false,
                    &["beta"],
                    &[],
                )]),
            ),
            (
                "skills-skipped",
                SkillRegistry::with_skipped(vec![SkippedSkill {
                    name: "broken-skill".to_string(),
                    reason: "manifest parse error".to_string(),
                }]),
            ),
            ("skills-avertie", test_registry_avertie()),
        ];

        for (name, registry) in agents {
            let agent_state = test_agent_state(
                test_async_db(),
                test_settings(),
                tier,
                home.clone(),
                mika_common::llm::ModelDriftCheck::NotApplicable,
                registry,
            );
            state.agents.insert(name.to_string(), Arc::new(agent_state));
        }

        state.default_agent = "skills-a".to_string();
        state
    }

    /// `GET /api/v1/skills<query>` with the internal token, body deserialized.
    /// Four tests share it rather than each recopying a `Request::builder`.
    async fn skills_get(app: Router, query: &str) -> (StatusCode, serde_json::Value) {
        let resp = app
            .oneshot(
                Request::builder()
                    .uri(format!("/api/v1/skills{query}"))
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        (status, serde_json::from_slice(&bytes).unwrap())
    }

    fn skill_names(body: &serde_json::Value) -> Vec<String> {
        body["skills"]
            .as_array()
            .expect("the response must carry a `skills` array")
            .iter()
            .map(|s| {
                s["name"]
                    .as_str()
                    .expect("each skill has a name")
                    .to_string()
            })
            .collect()
    }

    /// Critère 1 — the route serves the agent it was ASKED for, and the property
    /// filters apply to that agent.
    ///
    /// This is the flight's negative test: on main the route ignores `agent`, so
    /// one of the two halves fails whichever agent the `DashMap` happens to serve
    /// first — the two assertions cannot both hold under head-of-map semantics.
    #[tokio::test]
    async fn mika1727_the_skills_route_serves_the_agent_it_was_asked_for() {
        let state = test_state_skills_multi();
        state.ready.store(true, Ordering::Release);

        let (status, a) = skills_get(test_app(state.clone()), "?agent=skills-a").await;
        assert_eq!(status, StatusCode::OK);
        let mut names = skill_names(&a);
        names.sort();
        assert_eq!(names, vec!["alpha-always", "alpha-on-demand"]);
        assert!(
            !names.contains(&"beta-only".to_string()),
            "skills-a must not be served another agent's registry"
        );

        let (status, b) = skills_get(test_app(state.clone()), "?agent=skills-b").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(skill_names(&b), vec!["beta-only"]);

        // The mika#606 filters apply to the RESOLVED agent, not to a registry
        // picked by iteration order.
        let (status, filtered) =
            skills_get(test_app(state), "?agent=skills-a&always_on=true").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(skill_names(&filtered), vec!["alpha-always"]);
    }

    /// Critère 2 — an unknown agent is a 404 carrying the name that was asked
    /// for, and NO `skills` key: an empty list would read as "this agent has no
    /// skills" when it has no existence.
    #[tokio::test]
    async fn mika1727_an_unknown_agent_is_a_404_without_a_skills_key() {
        let state = test_state_skills_multi();
        state.ready.store(true, Ordering::Release);

        // The name is implausible ON DISK on purpose: `resolve_agent`'s slow path
        // reads `<global_home_dir>/agents/<name>/identity.toml` (= /tmp/mika-test
        // here), so a banal name could exist on a dev machine and turn this test
        // green for the wrong reason.
        let name = "agent-absent-v3c1";
        assert!(
            !std::path::Path::new("/tmp/mika-test/agents")
                .join(name)
                .join("identity.toml")
                .exists(),
            "the test name must not exist on disk, or the 404 proves nothing"
        );

        let (status, body) = skills_get(test_app(state), &format!("?agent={name}")).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        assert_eq!(body["error"], format!("agent '{name}' not found"));
        assert!(
            body.get("skills").is_none(),
            "a refused agent must not carry a skills field"
        );
    }

    /// Critère 3 — no `agent` param, and an empty one, both mean the server's
    /// DEFAULT agent; the root `agent` field names whoever was resolved.
    #[tokio::test]
    async fn mika1727_the_default_agent_answers_an_absent_or_empty_param() {
        let state = test_state_skills_multi();
        state.ready.store(true, Ordering::Release);

        for query in ["", "?agent="] {
            let (status, body) = skills_get(test_app(state.clone()), query).await;
            assert_eq!(status, StatusCode::OK, "query {query:?}");
            assert_eq!(body["agent"], "skills-a", "query {query:?}");
            let mut names = skill_names(&body);
            names.sort();
            assert_eq!(names, vec!["alpha-always", "alpha-on-demand"]);
        }

        // The field names the RESOLVED agent, not the default one — without this
        // third request a hardcoded `state.default_agent` would pass.
        let (status, body) = skills_get(test_app(state), "?agent=skills-b").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["agent"], "skills-b");
    }

    /// Critère 4 — the thirteen per-skill fields and the root `skipped`.
    ///
    /// Two requests, because no public constructor combines entries and skipped
    /// skills (écart É1). That pins the registry → response coupling on BOTH
    /// sides: were the handler reading another agent's `skipped`, the first half
    /// would redden too.
    #[tokio::test]
    async fn mika1727_each_served_skill_carries_the_thirteen_fields() {
        let state = test_state_skills_multi();
        state.ready.store(true, Ordering::Release);

        let (status, body) = skills_get(test_app(state.clone()), "?agent=skills-b").await;
        assert_eq!(status, StatusCode::OK);
        let skill = &body["skills"][0];
        assert_eq!(skill["name"], "beta-only");
        assert_eq!(skill["description"], "beta-only description");
        assert_eq!(skill["origin"], "marketplace");
        assert_eq!(skill["enabled"], true);
        assert_eq!(skill["always_on"], false);
        assert_eq!(skill["tools"], 0);
        assert_eq!(skill["has_override"], true);
        assert_eq!(skill["version"], "1.2.3");
        // The root timeout of the manifest, not an `effective_timeout` for a
        // provider the route does not know (the fixture's overrides carry 99).
        assert_eq!(skill["timeout_secs"], 45);
        assert_eq!(skill["keywords"], serde_json::json!(["beta"]));
        assert_eq!(skill["tool_names"], serde_json::json!([]));
        assert_eq!(skill["path"], "/tmp/mika-test/skills/beta-only");
        assert_eq!(
            skill["variants"],
            serde_json::json!({"total": 3, "providers": {"anthropic": 1, "openai": 0}}),
            "a provider with no model must appear with 0"
        );
        assert_eq!(
            body["skipped"],
            serde_json::json!([]),
            "an agent whose registry skipped nothing serves an empty list"
        );

        // An entry with a tool and a second keyword, so `tools`/`tool_names`
        // are not vacuously empty on every served skill.
        let (_, a) = skills_get(test_app(state.clone()), "?agent=skills-a&always_on=true").await;
        assert_eq!(a["skills"][0]["tools"], 1);
        assert_eq!(
            a["skills"][0]["tool_names"],
            serde_json::json!(["alpha_tool"])
        );

        let (status, skipped) = skills_get(test_app(state), "?agent=skills-skipped").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(skill_names(&skipped), Vec::<String>::new());
        assert_eq!(
            skipped["skipped"],
            serde_json::json!([{"name": "broken-skill", "reason": "manifest parse error"}])
        );
    }

    /// Critère 1 (V3c-2a-i) — the route serves the registry's validation
    /// `warnings`, and a property filter does not reach them.
    ///
    /// This is the flight's negative test: on main the root object has three
    /// keys, so `body["warnings"]` is `Null` and both halves redden.
    #[tokio::test]
    async fn mika1727_the_skills_route_serves_the_validation_warnings() {
        let state = test_state_skills_multi();
        state.ready.store(true, Ordering::Release);

        let (status, body) = skills_get(test_app(state.clone()), "?agent=skills-avertie").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            skill_names(&body),
            vec!["avertie"],
            "the warned skill stayed LOADED — it is not a skipped one"
        );
        // Both of the fixture's diagnostics, in the order `validate_skill`
        // pushes them (step 5b then step 8): a single message would make the
        // ordering half of critère 2 vacuous.
        assert_eq!(
            body["warnings"],
            serde_json::json!([{
                "name": "avertie",
                "messages": [
                    "[constraints] required_tools references 'outil_absent' which is not in \
                     this skill's tools.json — this is OK if it's an MCP tool or a dependency \
                     tool whose name does not follow the dep-prefix convention",
                    "no-op skill: no tools.json and no system_prompt.md",
                ],
            }])
        );

        // `always_on=true` drops the skill from `skills` — the fixture declares
        // `always_on = false` — and leaves `warnings` WHOLE.
        let (status, filtered) =
            skills_get(test_app(state), "?agent=skills-avertie&always_on=true").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(skill_names(&filtered), Vec::<String>::new());
        assert_eq!(filtered["warnings"], body["warnings"]);
    }

    /// Critère 2 — an agent whose registry warns about nothing serves `[]`, and
    /// the three keys V3c-1 shipped are untouched.
    #[tokio::test]
    async fn mika1727_an_agent_without_a_warning_serves_an_empty_warnings_list() {
        let state = test_state_skills_multi();
        state.ready.store(true, Ordering::Release);

        let (status, body) = skills_get(test_app(state), "?agent=skills-a").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            body["warnings"],
            serde_json::json!([]),
            "an empty list, never an absent key"
        );
        assert_eq!(body["agent"], "skills-a");
        let mut names = skill_names(&body);
        names.sort();
        assert_eq!(names, vec!["alpha-always", "alpha-on-demand"]);
        assert_eq!(body["skipped"], serde_json::json!([]));
    }

    // --- mika#2070: the caller's session id survives the whole server hop ------
    //
    // The unit tests on either side of this — metadata extraction in
    // `server::a2a`, adoption in `a2a_db` — both pass with the two call sites in
    // `handle_message_send` / `handle_message_stream` passing `None`. That is the
    // seam a refactor removing an "unused" parameter would silently cut, with CI
    // green and the measurement channel dead again. These tests POST a real
    // JSON-RPC body through the router and read back the session the task was
    // actually bound to.
    //
    // `returnImmediately` keeps the agent loop (and any LLM call) out of it: the
    // binding happens in `a2a_create_task`, before the loop would start.

    async fn a2a_post(app: Router, method: &str, params: serde_json::Value) -> serde_json::Value {
        let body = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params,
        });
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/a2a/mika")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            resp.status(),
            StatusCode::OK,
            "a2a request should be accepted"
        );
        let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }

    fn send_params(text: &str, caller_session_id: Option<&str>) -> serde_json::Value {
        let mut params = serde_json::json!({
            "message": {
                "messageId": "msg-1",
                "role": "user",
                "parts": [{"kind": "text", "text": text}],
                "kind": "message",
            },
            "configuration": {"returnImmediately": true},
        });
        if let Some(sid) = caller_session_id {
            params["metadata"] = serde_json::json!({
                mika_a2a::CALLER_SESSION_ID_KEY: sid,
            });
        }
        params
    }

    #[tokio::test]
    async fn message_send_binds_the_task_to_the_caller_session() {
        let state = test_state();
        let db = state.agents.get("mika").unwrap().db.clone();
        db.create_session("probe-a", "mika", "cli").await.unwrap();

        let resp = a2a_post(
            test_app(state),
            "message/send",
            send_params("hi", Some("probe-a")),
        )
        .await;

        let task_id = resp["result"]["id"].as_str().expect("task id in result");
        assert_eq!(
            db.a2a_get_session_id(task_id).await.unwrap(),
            Some("probe-a".to_string()),
            "the turn must run under the caller's session, not a minted one"
        );
    }

    #[tokio::test]
    async fn message_stream_binds_the_task_to_the_caller_session() {
        // `message/stream` has its own `a2a_create_task` call site, so the
        // parameter can go missing there while `message/send` still works.
        let state = test_state();
        let db = state.agents.get("mika").unwrap().db.clone();
        db.create_session("probe-b", "mika", "cli").await.unwrap();

        let resp = test_app(state)
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/a2a/mika")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        serde_json::json!({
                            "jsonrpc": "2.0", "id": 1,
                            "method": "message/stream",
                            "params": send_params("hi", Some("probe-b")),
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);

        // The first SSE frame carries the Task, whose id names the binding.
        let bytes = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            axum::body::to_bytes(resp.into_body(), 1 << 20),
        )
        .await
        .expect("stream should terminate")
        .unwrap();
        let text = String::from_utf8_lossy(&bytes);
        let task_id = text
            .lines()
            .filter_map(|l| l.strip_prefix("data: "))
            .filter_map(|d| serde_json::from_str::<serde_json::Value>(d).ok())
            .find_map(|v| {
                // The first frame is the Task itself (`/result/id`); later
                // status-update frames name it as `taskId`. Either identifies
                // the binding.
                ["/result/id", "/result/taskId", "/id", "/taskId"]
                    .iter()
                    .find_map(|ptr| v.pointer(ptr).and_then(|i| i.as_str()))
                    .map(str::to_string)
            })
            .unwrap_or_else(|| panic!("no task id in stream body: {text}"));

        assert_eq!(
            db.a2a_get_session_id(&task_id).await.unwrap(),
            Some("probe-b".to_string()),
            "the streaming path must bind to the caller's session too"
        );
    }

    #[tokio::test]
    async fn message_send_without_a_caller_session_mints_its_own() {
        // AC3 through the real server hop: no metadata key, no failure, and the
        // task is bound to a minted session exactly as before mika#2070.
        let state = test_state();
        let db = state.agents.get("mika").unwrap().db.clone();

        let resp = a2a_post(test_app(state), "message/send", send_params_turn("hi")).await;

        let task_id = resp["result"]["id"].as_str().expect("task id in result");
        assert_eq!(
            db.a2a_get_session_id(task_id).await.unwrap(),
            Some(format!("a2a-{task_id}"))
        );
    }

    #[tokio::test]
    async fn message_send_refuses_a_session_this_agent_does_not_own() {
        let state = test_state();
        let db = state.agents.get("mika").unwrap().db.clone();
        db.register_agent("mika-dev", "mika-dev", "").await.unwrap();
        db.create_session("dev-owned", "mika-dev", "cli")
            .await
            .unwrap();

        let resp = a2a_post(
            test_app(state),
            "message/send",
            send_params("hi", Some("dev-owned")),
        )
        .await;

        let task_id = resp["result"]["id"].as_str().expect("task id in result");
        assert_eq!(
            db.a2a_get_session_id(task_id).await.unwrap(),
            Some(format!("a2a-{task_id}")),
            "a session owned by another agent must not be adopted"
        );
    }

    // --- mika#2163: /a2a waits for a busy agent instead of refusing -----------
    //
    // The unit tests in `server::a2a_wait_queue` and the integration tests in
    // `tests/a2a_queue_contention.rs` prove the mechanism. These prove the
    // **wiring**: that both gates actually call it, on the real HTTP path, with
    // the real per-agent state. That distinction is the point — a refactor could
    // leave the queue module perfect and both gates still on `try_lock_owned()`,
    // with every mechanism test green.

    fn a2a_settings(depth: Option<usize>, wait_ms: Option<u64>, enabled: Option<bool>) -> Settings {
        let mut s = test_settings();
        s.a2a_queue_max_depth = depth;
        s.a2a_queue_wait_timeout_ms = wait_ms;
        s.a2a_queue_enabled = enabled;
        s
    }

    /// Clone the pieces of the agent's state a test needs, without holding a
    /// DashMap shard guard across an await point.
    fn agent_bits(
        state: &AppState,
    ) -> (
        Arc<tokio::sync::Mutex<()>>,
        Arc<tokio::sync::Semaphore>,
        AsyncDatabase,
    ) {
        let agent = state.agents.get("mika").expect("test agent");
        (
            agent.agent_lock.clone(),
            agent.a2a_wait_slots.clone(),
            agent.db.clone(),
        )
    }

    /// Spin until `f` holds or the deadline passes. Returns whether it held.
    async fn until(deadline: std::time::Duration, mut f: impl FnMut() -> bool) -> bool {
        let start = std::time::Instant::now();
        while start.elapsed() < deadline {
            if f() {
                return true;
            }
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        f()
    }

    /// Params that make the request **need a turn**, and therefore the agent lock.
    ///
    /// `send_params` sets `returnImmediately`, which since mika#2163 deliberately
    /// takes neither the lock nor a place in the wait line. Every contention test
    /// below must use this shape instead, or it would assert nothing: the request
    /// would sail past the gate it is supposed to be exercising.
    fn send_params_turn(text: &str) -> serde_json::Value {
        serde_json::json!({
            "message": {
                "messageId": "msg-turn",
                "role": "user",
                "parts": [{"kind": "text", "text": text}],
                "kind": "message",
            },
        })
    }

    fn send_params_ctx(text: &str, context_id: &str) -> serde_json::Value {
        serde_json::json!({
            "message": {
                "messageId": "msg-ctx",
                "role": "user",
                "parts": [{"kind": "text", "text": text}],
                "contextId": context_id,
                "kind": "message",
            },
            "configuration": {"returnImmediately": true},
        })
    }

    /// T1 / AC4 — `message/send` against a busy agent **waits and succeeds**.
    ///
    /// This is the ticket. Before mika#2163 the same call answered
    /// `-32603 "Agent is busy"` and the caller lost its turn; the measured
    /// consequence was a grooming architect pass refused five times in a row.
    ///
    /// Real concurrency, not two sequential calls: the lock is genuinely held by
    /// another task while the request is in flight, so the handler must actually
    /// park in the wait line. A sequential test would pass on the old code too.
    #[tokio::test]
    async fn a2a_send_waits_for_a_busy_agent_instead_of_refusing() {
        let state = test_state_with_settings(a2a_settings(None, Some(10_000), None));
        let (lock, slots, _db) = agent_bits(&state);

        let held = Arc::clone(&lock).lock_owned().await;
        let app = test_app(state.clone());
        let call =
            tokio::spawn(
                async move { a2a_post(app, "message/send", send_params_turn("hi")).await },
            );

        // The caller is in the line, not refused: one place is taken and the
        // request has not answered.
        assert!(
            until(std::time::Duration::from_secs(5), || slots
                .available_permits()
                == 7)
            .await,
            "the request should be waiting in the bounded line"
        );
        assert!(
            !call.is_finished(),
            "it must not have answered while the lock is held"
        );

        drop(held);
        let resp = tokio::time::timeout(std::time::Duration::from_secs(10), call)
            .await
            .expect("the waiter must be released once the lock frees")
            .unwrap();

        assert!(
            resp.get("error").is_none(),
            "a busy agent must produce a wait, not a refusal: {resp}"
        );
        assert!(
            resp["result"]["id"].as_str().is_some(),
            "expected a Task: {resp}"
        );
        assert_eq!(
            slots.available_permits(),
            8,
            "the place must be handed back"
        );
    }

    /// T6 / AC1 — the same property on the second gate.
    ///
    /// `message/stream` takes the lock at its own call site and holds it inside a
    /// spawned task. A fix applied to `message/send` alone leaves every streaming
    /// caller on the old refusal, which is precisely why AC1 names both.
    #[tokio::test]
    async fn a2a_stream_waits_for_a_busy_agent_instead_of_refusing() {
        let state = test_state_with_settings(a2a_settings(None, Some(10_000), None));
        let (lock, slots, _db) = agent_bits(&state);

        let held = Arc::clone(&lock).lock_owned().await;
        let app = test_app(state.clone());
        let call = tokio::spawn(async move {
            let resp = app
                .oneshot(
                    Request::builder()
                        .method("POST")
                        .uri("/a2a/mika")
                        .header("content-type", "application/json")
                        .header("authorization", "Bearer test-token-secret")
                        .body(Body::from(
                            serde_json::json!({
                                "jsonrpc": "2.0", "id": 1,
                                "method": "message/stream",
                                "params": send_params_turn("hi"),
                            })
                            .to_string(),
                        ))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::OK);
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
                .await
                .unwrap();
            String::from_utf8_lossy(&bytes).to_string()
        });

        assert!(
            until(std::time::Duration::from_secs(5), || slots
                .available_permits()
                == 7)
            .await,
            "the streaming caller should hold a place while it waits"
        );

        drop(held);
        let body = tokio::time::timeout(std::time::Duration::from_secs(30), call)
            .await
            .expect("the streaming waiter must be released")
            .unwrap();

        assert!(
            !body.contains("Agent is busy"),
            "the streaming gate must wait, not refuse: {body}"
        );
        assert!(body.contains("data: "), "expected SSE frames: {body}");
    }

    /// T2 / AC5 — with the kill-switch off, today's refusal is byte-for-byte
    /// unchanged, `-32603` included.
    ///
    /// This test must fail if anyone "improves" the disabled path. A rollback
    /// that also changed the error code would not be a rollback, and an operator
    /// reaching for the switch mid-incident is not in a position to discover that.
    #[tokio::test]
    async fn a2a_send_with_the_queue_disabled_refuses_exactly_as_before() {
        let state = test_state_with_settings(a2a_settings(None, None, Some(false)));
        let (lock, slots, _db) = agent_bits(&state);

        let _held = Arc::clone(&lock).lock_owned().await;
        let resp = a2a_post(test_app(state), "message/send", send_params_turn("hi")).await;

        assert_eq!(resp["error"]["code"], -32603);
        assert_eq!(resp["error"]["message"], "Agent is busy");
        assert!(
            resp["error"].get("data").is_none(),
            "the legacy refusal carried no data and must not grow one"
        );
        assert_eq!(
            slots.available_permits(),
            8,
            "the disabled path must not take a place in a line it does not use"
        );
    }

    /// T3 / AC2, AC6 — a saturated line refuses immediately, and the refusal says
    /// which of the two refusals it is, plus how long to wait.
    #[tokio::test]
    async fn a2a_send_refuses_with_queue_full_when_the_line_is_saturated() {
        let state = test_state_with_settings(a2a_settings(Some(1), Some(10_000), None));
        let (lock, slots, _db) = agent_bits(&state);

        let held = Arc::clone(&lock).lock_owned().await;
        let app = test_app(state.clone());
        let first =
            tokio::spawn(
                async move { a2a_post(app, "message/send", send_params_turn("first")).await },
            );

        assert!(
            until(std::time::Duration::from_secs(5), || slots
                .available_permits()
                == 0)
            .await,
            "the first caller should occupy the only place"
        );

        let resp = a2a_post(test_app(state), "message/send", send_params_turn("second")).await;

        assert_eq!(resp["error"]["code"], mika_a2a::jsonrpc::AGENT_BUSY);
        assert_eq!(resp["error"]["message"], "Agent is busy");
        assert_eq!(resp["error"]["data"]["reason"], "queue_full");
        assert_eq!(resp["error"]["data"]["queue_depth"], 1);
        assert_eq!(resp["error"]["data"]["retry_after_ms"], 10_000);

        drop(held);
        let _ = tokio::time::timeout(std::time::Duration::from_secs(10), first).await;
    }

    /// T4 / AC2, AC6 — a spent wait is a different refusal from a full line, and
    /// must not be reported as one. A caller that waited its turn needs to know
    /// the turn never came, not that it was turned away at the door.
    #[tokio::test]
    async fn a2a_send_refuses_with_wait_timeout_when_the_lock_never_frees() {
        let state = test_state_with_settings(a2a_settings(None, Some(60), None));
        let (lock, slots, _db) = agent_bits(&state);

        let _held = Arc::clone(&lock).lock_owned().await;
        let resp = a2a_post(test_app(state), "message/send", send_params_turn("hi")).await;

        assert_eq!(resp["error"]["code"], mika_a2a::jsonrpc::AGENT_BUSY);
        assert_eq!(resp["error"]["data"]["reason"], "wait_timeout");
        assert_eq!(resp["error"]["data"]["retry_after_ms"], 60);
        assert_eq!(
            slots.available_permits(),
            8,
            "a spent wait must release its place"
        );
    }

    /// AC5 on the **streaming** port — the half the first cut of this fix got
    /// wrong, and which no test then covered.
    ///
    /// With the kill-switch off, the pre-mika#2163 handler answered a busy agent
    /// with a JSON-RPC `-32603` **response**: no task row, no broadcaster, no SSE
    /// stream, no spawn. An implementation that merely defers the `try_lock` into
    /// the spawned task answers `200 OK` with an open stream that later carries a
    /// `failed` frame — a different wire contract, reached by an operator who
    /// believes they turned the feature off, and paid for with a spawn and two
    /// database writes per refused request. "Verbatim" has to mean the shape of
    /// the answer, not just its error code.
    #[tokio::test]
    async fn a2a_stream_with_the_queue_disabled_refuses_exactly_as_before() {
        let state = test_state_with_settings(a2a_settings(None, None, Some(false)));
        let (lock, slots, db) = agent_bits(&state);

        let _held = Arc::clone(&lock).lock_owned().await;
        let resp = test_app(state.clone())
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/a2a/mika")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        serde_json::json!({
                            "jsonrpc": "2.0", "id": 1,
                            "method": "message/stream",
                            "params": send_params_ctx("hi", "ctx-disabled"),
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);

        let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
            .await
            .unwrap();
        let text = String::from_utf8_lossy(&bytes);
        assert!(
            !text.starts_with("data: "),
            "the legacy refusal is a JSON-RPC body, not an SSE stream: {text}"
        );
        let body: serde_json::Value = serde_json::from_slice(&bytes)
            .unwrap_or_else(|_| panic!("expected a JSON-RPC error body, got: {text}"));
        assert_eq!(body["error"]["code"], -32603);
        assert_eq!(body["error"]["message"], "Agent is busy");
        assert!(body["error"].get("data").is_none());

        assert_eq!(
            db.a2a_find_task_id_by_context("ctx-disabled")
                .await
                .unwrap(),
            None,
            "the legacy path refused before creating a task row, and must still"
        );
        assert_eq!(slots.available_permits(), 8);
    }

    /// `returnImmediately` must neither wait nor consume a place.
    ///
    /// That branch creates the task row and returns it in `submitted`; it never
    /// runs the agent loop, so it never needs the lock that exists to serialise
    /// turns. Taking it was harmless before mika#2163 — a `try_lock` — and stops
    /// being harmless under a wait: a fire-and-forget caller would park for the
    /// whole budget and hold a place in front of callers that do need a turn.
    #[tokio::test]
    async fn a2a_send_return_immediately_neither_waits_nor_takes_a_place() {
        // A wait budget long enough that a regression would hang the test rather
        // than pass it by accident.
        let state = test_state_with_settings(a2a_settings(None, Some(600_000), None));
        let (lock, slots, _db) = agent_bits(&state);

        let _held = Arc::clone(&lock).lock_owned().await;
        let resp = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            a2a_post(test_app(state), "message/send", send_params("hi", None)),
        )
        .await
        .expect("returnImmediately must not park behind a held lock");

        assert!(
            resp.get("error").is_none(),
            "must not be refused either: {resp}"
        );
        assert!(resp["result"]["id"].as_str().is_some());
        assert_eq!(
            slots.available_permits(),
            8,
            "a caller that never runs a turn must not hold a place in the line"
        );
    }

    /// T8 / AC7 — a streaming caller that hangs up mid-wait never runs a turn.
    ///
    /// This is the risk mika#2163 creates rather than removes: before it, nobody
    /// waited, so nobody could abandon a wait. A spawned task is not cancelled by
    /// the client going away, so without the `select!` against `tx.closed()` the
    /// task would take the lock, run a full agent turn nobody reads, and hold its
    /// place in front of the next caller.
    ///
    /// **What this test measures, and what it does not.** Dropping the response
    /// body here drops the SSE receiver directly, in-process — so it pins the
    /// mechanism (last receiver dropped ⇒ abandonment lands *before* the lock is
    /// acquired) and the accounting (the place comes back). It does **not**
    /// measure the over-the-wire detection delay: on a real connection the
    /// receiver is dropped only once hyper notices the peer is gone, which the
    /// stream's `KeepAlive` bounds by making it write periodically. That bound is
    /// a property of the transport, not of this code, and this harness has no
    /// transport. Saying so is the point: an in-process assertion must not be
    /// read as a network measurement.
    #[tokio::test]
    async fn a2a_stream_abandoned_mid_wait_never_starts_a_turn() {
        let state = test_state_with_settings(a2a_settings(None, Some(60_000), None));
        let (lock, slots, db) = agent_bits(&state);

        let held = Arc::clone(&lock).lock_owned().await;
        let resp = test_app(state.clone())
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/a2a/mika")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        serde_json::json!({
                            "jsonrpc": "2.0", "id": 1,
                            "method": "message/stream",
                            "params": send_params_ctx("hi", "ctx-abandon"),
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            resp.status(),
            StatusCode::OK,
            "the stream must open before the wait"
        );

        assert!(
            until(std::time::Duration::from_secs(5), || slots
                .available_permits()
                == 7)
            .await,
            "the spawned task should be holding a place while it waits"
        );

        // The caller hangs up.
        let started = std::time::Instant::now();
        drop(resp.into_body());

        assert!(
            until(std::time::Duration::from_secs(5), || slots
                .available_permits()
                == 8)
            .await,
            "abandoning the wait must hand the place back"
        );
        let detected_ms = started.elapsed().as_millis();
        println!(
            "AC7 in-process abandonment detected in {detected_ms}ms (transport delay not exercised)"
        );

        // Release the lock. If the abandonment had lost its race, this is when the
        // orphan turn would start.
        drop(held);
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;

        let task_id = db
            .a2a_find_task_id_by_context("ctx-abandon")
            .await
            .unwrap()
            .expect("the task row is created before the wait");
        assert_eq!(
            db.a2a_get_task_state(&task_id).await.unwrap().as_deref(),
            Some("canceled"),
            "an abandoned caller must leave a canceled task, never a turn that ran"
        );
    }

    #[tokio::test]
    async fn test_health_returns_503_before_ready() {
        let state = test_state();
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::SERVICE_UNAVAILABLE);
    }

    #[tokio::test]
    async fn test_health_returns_200_after_ready() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["status"], "ok");
        assert!(json["uptime_secs"].is_number());
    }

    // mika#1735: /healthz is a pure liveness probe — 200 unconditionally when
    // the router is up, distinct from /health's combined liveness+readiness.
    #[tokio::test]
    async fn test_healthz_returns_200_before_ready() {
        let state = test_state();
        // Do NOT flip state.ready — /healthz must still return 200.
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/healthz")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["status"], "ok");
        // Pure liveness omits uptime_secs — the field is skipped when None.
        assert!(json.get("uptime_secs").is_none());
    }

    #[tokio::test]
    async fn test_healthz_returns_200_after_ready() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/healthz")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["status"], "ok");
        assert!(json.get("uptime_secs").is_none());
    }

    #[tokio::test]
    async fn test_message_returns_401_without_token() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"r1"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_message_returns_401_with_wrong_token() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer wrong-token")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"r1"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_message_returns_202_accepted() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hello mika","chat_id":456,"channel":"telegram","request_id":"req-001"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::ACCEPTED);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["request_id"], "req-001");
        assert_eq!(json["status"], "accepted");
    }

    #[tokio::test]
    async fn test_message_returns_400_for_empty_text() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"","chat_id":123,"channel":"telegram","request_id":"r1"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    #[tokio::test]
    async fn test_message_returns_429_when_busy() {
        // Kill-switch path (mika#1870 AC9): with the bounded queue disabled, a
        // busy lock yields the legacy 429-reject with no enqueue.
        let mut disabled = test_settings();
        disabled.webhook_queue_enabled = Some(false);
        let state = test_state_with_settings(disabled);
        state.ready.store(true, Ordering::Release);

        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let _guard = agent_state.agent_lock.clone().lock_owned().await;

        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"r2"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::TOO_MANY_REQUESTS);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["error"], "agent busy");
    }

    #[tokio::test]
    async fn test_rate_limit_trip_emits_audit_event() {
        // mika#1710 AC3: the busy-lock 429 path emits a `rate_limit_trip` audit
        // event so the trip is visible to the orchestrator. Exercised with the
        // bounded queue disabled (legacy path, mika#1870 AC9).
        let mut disabled = test_settings();
        disabled.webhook_queue_enabled = Some(false);
        let state = test_state_with_settings(disabled);
        state.ready.store(true, Ordering::Release);

        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let db = agent_state.db.clone();
        let _guard = agent_state.agent_lock.clone().lock_owned().await;

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"trip-1"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::TOO_MANY_REQUESTS);

        let events = db.get_audit_events("system").await.unwrap();
        let trips: Vec<_> = events
            .iter()
            .filter(|e| e.tool_name == "rate_limit_trip")
            .collect();
        assert_eq!(
            trips.len(),
            1,
            "exactly one rate_limit_trip audit row expected"
        );
        assert_eq!(trips[0].target_key, "agent:mika");
        assert_eq!(trips[0].after_value.as_deref(), Some("request_id=trip-1"));
    }

    #[tokio::test]
    async fn test_rate_limit_trip_audit_throttled() {
        // mika#1710 AC3 volume guard: N rapid 429s within the interval emit at most
        // one audit row per agent — the audit write must not itself become a flood.
        // Exercised with the bounded queue disabled (legacy path, mika#1870 AC9).
        let mut disabled = test_settings();
        disabled.webhook_queue_enabled = Some(false);
        let state = test_state_with_settings(disabled);
        state.ready.store(true, Ordering::Release);

        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let db = agent_state.db.clone();
        let _guard = agent_state.agent_lock.clone().lock_owned().await;

        let app = test_app(state);
        for i in 0..3 {
            let resp = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method("POST")
                        .uri("/message")
                        .header("content-type", "application/json")
                        .header("authorization", "Bearer test-token-secret")
                        .body(Body::from(format!(
                            r#"{{"text":"hi","chat_id":123,"channel":"telegram","request_id":"trip-{i}"}}"#
                        )))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::TOO_MANY_REQUESTS);
        }

        let events = db.get_audit_events("system").await.unwrap();
        let trips = events
            .iter()
            .filter(|e| e.tool_name == "rate_limit_trip")
            .count();
        assert_eq!(
            trips, 1,
            "rapid 429s within the throttle interval must emit at most one audit row"
        );
    }

    #[tokio::test]
    async fn test_message_enqueues_when_busy_instead_of_429() {
        // mika#1870 AC3: with the bounded queue enabled (default), a busy agent
        // no longer 429s — the request is accepted (202) and held in the queue for
        // the drain worker. This is the core behavioral change from the legacy
        // 429-reject path (asserted in test_message_returns_429_when_busy).
        let state = test_state();
        state.ready.store(true, Ordering::Release);

        let agent_state = state.agents.get("mika").unwrap().value().clone();
        // Hold the lock so the legacy path *would* have 429'd.
        let _guard = agent_state.agent_lock.clone().lock_owned().await;

        assert_eq!(agent_state.webhook_queue_v2.depth().await, 0);

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"q1"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        // Accepted, not 429 — and byte-identical accepted-case response.
        assert_eq!(resp.status(), StatusCode::ACCEPTED);
        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["status"], "accepted");

        // The message was enqueued (no drain worker runs in this router-only test).
        assert_eq!(
            agent_state.webhook_queue_v2.depth().await,
            1,
            "busy-agent message must enqueue rather than 429"
        );
    }

    // ---- mika#2671 phase B — anti-rebond à l'ingestion ---------------------

    async fn mika2671_post(app: Router, text: &str, rid: &str) -> StatusCode {
        let body = serde_json::json!({
            "text": text, "channel": "github", "request_id": rid
        })
        .to_string();
        app.oneshot(
            Request::builder()
                .method("POST")
                .uri("/message")
                .header("content-type", "application/json")
                .header("authorization", "Bearer test-token-secret")
                .body(Body::from(body))
                .unwrap(),
        )
        .await
        .unwrap()
        .status()
    }

    const MIKA2671_SYNC: &str = "[GitHub] PR synchronize: senara-solutions/mika#2659 \u{2014} fix: x (branch: b)\nhttps://github.com/senara-solutions/mika/pull/2659";

    /// AC1 à l'ingestion : un `synchronize` est accepté, retenu (pas en file) et
    /// inscrit durablement au registre avec son identité.
    #[tokio::test]
    async fn mika2671_un_synchronize_est_retenu_et_inscrit() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let app = test_app(state);
        assert_eq!(
            mika2671_post(app, MIKA2671_SYNC, "s1").await,
            StatusCode::ACCEPTED
        );
        assert_eq!(agent_state.webhook_queue_v2.depth().await, 0);
        assert!(
            agent_state
                .sync_debounce
                .is_held("pr:senara-solutions/mika#2659")
        );
        let pending = agent_state
            .db
            .list_pending_audit_holds(
                crate::qa_head_supersession::SYNC_OBSERVED_TOOL,
                sync_debounce::HELD_STAGE,
                "1970-01-01T00:00:00Z",
                "2999-01-01T00:00:00Z",
            )
            .await
            .unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].identity, "request_id=s1");
        assert_eq!(pending[0].text, MIKA2671_SYNC);
    }

    /// Hors canal `github`, un texte classé `synchronize` n'est pas retenu : son
    /// tour n'écrirait jamais de ligne de démarrage, et la retenue resterait
    /// pendante pour toujours (revue de code).
    #[tokio::test]
    async fn mika2671_hors_github_rien_nest_retenu() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let body = serde_json::json!({
            "text": MIKA2671_SYNC, "channel": "telegram", "request_id": "t1", "chat_id": 1
        })
        .to_string();
        let resp = test_app(state)
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(body))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::ACCEPTED);
        assert_eq!(agent_state.webhook_queue_v2.depth().await, 1);
        assert!(
            !agent_state
                .sync_debounce
                .is_held("pr:senara-solutions/mika#2659")
        );
    }

    /// AC4 contrôle négatif dédié : une retenue en cours pour la PR, puis
    /// `opened`, `ready_for_review`, `review_requested` sur la MÊME PR ⇒ chacun
    /// part en file immédiatement, la retenue intacte.
    #[tokio::test]
    async fn mika2671_les_demandes_de_revue_ne_sont_jamais_retardees() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        // Le drain ne tourne pas dans ce test : les événements restent en file.
        let _guard = agent_state.agent_lock.clone().lock_owned().await;
        let app = test_app(state);
        mika2671_post(app.clone(), MIKA2671_SYNC, "s1").await;
        for (i, action) in ["opened", "ready_for_review", "review_requested"]
            .iter()
            .enumerate()
        {
            let text = format!(
                "[GitHub] PR {action}: senara-solutions/mika#2659 \u{2014} fix: x (branch: b)\nhttps://github.com/senara-solutions/mika/pull/2659"
            );
            assert_eq!(
                mika2671_post(app.clone(), &text, &format!("r{i}")).await,
                StatusCode::ACCEPTED
            );
        }
        assert_eq!(agent_state.webhook_queue_v2.depth().await, 3);
        assert!(
            agent_state
                .sync_debounce
                .is_held("pr:senara-solutions/mika#2659")
        );
    }

    #[tokio::test]
    async fn test_message_enqueue_emits_audit_event() {
        // mika#1870 AC5: an enqueue writes a `webhook_queue_enqueued` audit event.
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let db = agent_state.db.clone();
        // Hold the lock so the item stays queued (no drain worker in this test).
        let _guard = agent_state.agent_lock.clone().lock_owned().await;

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hello mika","chat_id":123,"channel":"telegram","request_id":"aq1"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::ACCEPTED);

        let events = db.get_audit_events("system").await.unwrap();
        let enqueued: Vec<_> = events
            .iter()
            .filter(|e| e.tool_name == "webhook_queue_enqueued")
            .collect();
        assert_eq!(enqueued.len(), 1, "exactly one webhook_queue_enqueued row");
        assert_eq!(enqueued[0].target_key, "agent:mika");
        assert!(
            enqueued[0]
                .after_value
                .as_deref()
                .unwrap_or("")
                .contains("event_kind=other"),
            "audit records the classified event kind"
        );
    }

    #[tokio::test]
    async fn test_message_stores_chat_id() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let app = test_app(state);

        let _resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":789,"channel":"telegram","request_id":"r3"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        tokio::time::sleep(std::time::Duration::from_millis(50)).await;

        let chat_id = db.get_customer_config("chat_id").await.unwrap();
        assert_eq!(chat_id, Some("789".to_string()));
    }

    #[tokio::test]
    async fn test_heartbeat_endpoint_removed() {
        // /heartbeat is no longer an HTTP endpoint — the task engine handles it internally
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/heartbeat")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"request_id":"hb1"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // Route no longer exists — expect 404 or 405
        assert!(
            resp.status() == StatusCode::NOT_FOUND
                || resp.status() == StatusCode::METHOD_NOT_ALLOWED,
            "expected 404/405, got {}",
            resp.status()
        );
    }

    #[tokio::test]
    async fn test_message_with_agent_field() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"r-agent","agent":"mika"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::ACCEPTED);
    }

    #[tokio::test]
    async fn test_message_with_unknown_agent() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"r-bad","agent":"nonexistent"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn test_message_with_images_accepted() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"[Photo]","chat_id":456,"channel":"telegram","request_id":"img-001","images":[{"media_type":"image/jpeg","data":"dGVzdA=="}]}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::ACCEPTED);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["request_id"], "img-001");
        assert_eq!(json["status"], "accepted");
    }

    #[tokio::test]
    async fn test_message_without_images_backward_compat() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(
                        r#"{"text":"hello","chat_id":456,"channel":"telegram","request_id":"compat-001"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::ACCEPTED);
    }

    #[tokio::test]
    async fn test_message_request_deserializes_images() {
        let json = r#"{
            "text": "[Photo]",
            "chat_id": 42,
            "channel": "telegram",
            "request_id": "r1",
            "images": [
                {"media_type": "image/jpeg", "data": "base64data1"},
                {"media_type": "image/png", "data": "base64data2"}
            ]
        }"#;
        let req: super::types::MessageRequest = serde_json::from_str(json).unwrap();
        assert_eq!(req.text, "[Photo]");
        let images = req.images.unwrap();
        assert_eq!(images.len(), 2);
        assert_eq!(images[0].media_type, "image/jpeg");
        assert_eq!(images[1].media_type, "image/png");
    }

    #[tokio::test]
    async fn test_message_request_deserializes_without_images() {
        let json = r#"{"text":"hello","chat_id":42,"channel":"telegram","request_id":"r2"}"#;
        let req: super::types::MessageRequest = serde_json::from_str(json).unwrap();
        assert_eq!(req.text, "hello");
        assert!(req.images.is_none());
    }

    #[tokio::test]
    async fn test_image_payload_converts_to_agent_params_image_source() {
        use super::types::ImagePayload;
        use mika_common::claude::ImageSource;

        let payloads = vec![
            ImagePayload {
                media_type: "image/jpeg".to_string(),
                data: "dGVzdC1qcGVn".to_string(),
            },
            ImagePayload {
                media_type: "image/png".to_string(),
                data: "dGVzdC1wbmc=".to_string(),
            },
        ];
        let user_images: Vec<ImageSource> = payloads
            .into_iter()
            .map(|img| ImageSource {
                source_type: "base64".to_string(),
                media_type: img.media_type,
                data: img.data,
            })
            .collect();

        assert_eq!(user_images.len(), 2);
        assert_eq!(user_images[0].source_type, "base64");
        assert_eq!(user_images[0].media_type, "image/jpeg");
    }

    #[tokio::test]
    async fn test_message_with_multiple_image_types_accepted() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let body = serde_json::json!({
            "text": "describe these images",
            "chat_id": 456,
            "channel": "telegram",
            "request_id": "multi-img-001",
            "images": [
                {"media_type": "image/jpeg", "data": "dGVzdC1qcGVn"},
                {"media_type": "image/png", "data": "dGVzdC1wbmc="},
            ]
        });

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::ACCEPTED);
    }

    #[tokio::test]
    async fn test_message_empty_text_with_images_accepted() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let body = serde_json::json!({
            "text": "",
            "chat_id": 456,
            "channel": "telegram",
            "request_id": "img-only-001",
            "images": [{"media_type": "image/jpeg", "data": "dGVzdA=="}]
        });

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::ACCEPTED);
    }

    #[tokio::test]
    async fn test_message_rejects_unsupported_image_media_type() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let body = serde_json::json!({
            "text": "look at this",
            "chat_id": 456,
            "channel": "telegram",
            "request_id": "bad-img-001",
            "images": [{"media_type": "image/bmp", "data": "dGVzdA=="}]
        });

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let error = json["error"].as_str().unwrap();
        assert!(error.contains("unsupported media_type"));
        assert!(error.contains("image/bmp"));
    }

    #[tokio::test]
    async fn test_message_empty_images_array_with_empty_text_rejected() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let body = serde_json::json!({
            "text": "",
            "chat_id": 456,
            "channel": "telegram",
            "request_id": "empty-arr-001",
            "images": []
        });

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    // -- POST /tasks/{id}/complete tests --

    async fn create_callback_task(db: &AsyncDatabase) -> String {
        db.create_task(crate::db::NewTask {
            agent_id: db.agent_id.clone(),
            team_run_id: None,
            parent_task_id: None,
            depth: 0,
            label: "analyze-codebase".to_string(),
            trigger_type: "callback".to_string(),
            cron_expr: None,
            event_source: None,
            event_offset_secs: None,
            condition_expr: None,
            next_fire_at: None,
            timeout_at: None,
            action_type: "resume_agent".to_string(),
            action_config: "{}".to_string(),
            input_context: None,
            created_by_session: None,
            created_trace_id: None,
            reference_url: None,
            source: None,
            metadata: None,
            r#type: None,
            dispatch_class: None,
        })
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn test_task_complete_not_found() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/tasks/00000000-0000-0000-0000-000000000000/complete")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"result":"analysis done"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn test_task_complete_success() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let task_id = create_callback_task(&db).await;
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("/tasks/{task_id}/complete"))
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"result":"3 vulnerabilities found"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["status"], "completed");
        assert_eq!(json["task_id"], task_id);

        // Verify the task was marked completed in DB
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        let task = db.get_task(&task_id).await.unwrap().unwrap();
        assert_eq!(task.status, "completed");
        assert_eq!(task.result.as_deref(), Some("3 vulnerabilities found"));
    }

    #[tokio::test]
    async fn test_task_complete_empty_result_rejected() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let task_id = create_callback_task(&db).await;
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("/tasks/{task_id}/complete"))
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"result":""}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    #[tokio::test]
    async fn test_task_complete_requires_auth() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/tasks/some-task-id/complete")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"result":"done"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_task_complete_already_completed_returns_conflict() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let task_id = create_callback_task(&db).await;

        // Mark the task completed before the HTTP request
        let transitioned = db
            .update_task_completed(&task_id, Some("first result"))
            .await
            .unwrap();
        assert!(transitioned, "task should have transitioned to completed");

        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("/tasks/{task_id}/complete"))
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"result":"second attempt"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::CONFLICT);

        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["task_id"], task_id);
        assert!(
            json["error"]
                .as_str()
                .unwrap()
                .contains("cannot be completed")
        );
    }

    #[tokio::test]
    async fn test_task_complete_non_callback_task_rejected() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();

        // Create a time-triggered task (not callback)
        let task_id = db
            .create_task(crate::db::NewTask {
                agent_id: db.agent_id.clone(),
                team_run_id: None,
                parent_task_id: None,
                depth: 0,
                label: "reminder".to_string(),
                trigger_type: "time".to_string(),
                cron_expr: None,
                event_source: None,
                event_offset_secs: None,
                condition_expr: None,
                next_fire_at: Some("2286-11-20T17:46:39Z".to_string()),
                timeout_at: None,
                action_type: "send_message".to_string(),
                action_config: r#"{"text":"hi"}"#.to_string(),
                input_context: None,
                created_by_session: None,
                created_trace_id: None,
                reference_url: None,
                source: None,
                metadata: None,
                r#type: None,
                dispatch_class: None,
            })
            .await
            .unwrap();

        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("/tasks/{task_id}/complete"))
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"result":"done"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        let body = axum::body::to_bytes(resp.into_body(), 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json["error"].as_str().unwrap().contains("callback"));
    }

    // ===== Dashboard endpoint tests =====

    pub(super) fn test_state_with_dashboard_token() -> AppState {
        let mut state = test_state();
        state.dashboard_token = Some(SecretString::from("dashboard-token-secret"));
        state
    }

    #[tokio::test]
    async fn test_timeline_returns_paginated_empty() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["total"], 0);
        assert_eq!(json["page"], 1);
        assert_eq!(json["per_page"], 50);
        assert!(json["data"].as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn test_timeline_with_pagination_params() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline?page=2&per_page=10")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["page"], 2);
        assert_eq!(json["per_page"], 10);
    }

    #[tokio::test]
    async fn test_timeline_with_filters() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline?agent_id=mika&event_type=message")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_timeline_returns_data_after_message_insert() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();

        // Insert a message so the timeline view has data
        db.save_message("test-session", "user", "hello timeline", None)
            .await
            .unwrap();

        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json["total"].as_u64().unwrap() >= 1);
        assert!(!json["data"].as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn test_agents_list_returns_agents() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        // Should contain at least the default "mika" agent
        let agents = json.as_array().unwrap();
        assert!(!agents.is_empty());
        let mika = agents.iter().find(|a| a["id"] == "mika");
        assert!(mika.is_some(), "expected 'mika' agent in list");
    }

    #[tokio::test]
    async fn test_sessions_list_returns_paginated() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/sessions")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json["total"].is_number());
        assert!(json["data"].is_array());
        assert_eq!(json["page"], 1);
    }

    #[tokio::test]
    async fn test_session_detail_not_found() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/sessions/nonexistent-session")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn test_session_detail_found() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // The test_async_db() creates "test-session" during setup
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/sessions/test-session")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["id"], "test-session");
    }

    #[tokio::test]
    async fn test_session_messages_returns_paginated() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();

        db.save_message("test-session", "user", "hi", None)
            .await
            .unwrap();
        db.save_message("test-session", "assistant", "hello!", None)
            .await
            .unwrap();

        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/sessions/test-session/messages")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["total"], 2);
        let msgs = json["data"].as_array().unwrap();
        assert_eq!(msgs.len(), 2);
    }

    #[tokio::test]
    async fn test_trace_detail_returns_empty_for_unknown() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline/trace/00000000000000000000000000000000")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json.as_array().unwrap().is_empty());
    }

    #[tokio::test]
    async fn test_trace_messages_returns_matching_messages() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().value().db.clone();

        let trace_id = "aabb0011ccddeeff0011223344556677";
        db.save_message_with_metadata(
            "test-session",
            "user",
            "traced message",
            None,
            Some(trace_id),
            false,
        )
        .await
        .unwrap();

        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri(format!("/api/v1/timeline/trace/{trace_id}/messages"))
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: Vec<serde_json::Value> = serde_json::from_slice(&body).unwrap();
        assert_eq!(json.len(), 1);
        assert_eq!(json[0]["content"], "traced message");
        assert_eq!(json[0]["role"], "user");
    }

    // ===== Auth split tests =====

    #[tokio::test]
    async fn test_dashboard_token_accepted_on_api_routes() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Dashboard token should work on /api/v1/* routes
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_dashboard_token_accepted_on_agents_route() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_dashboard_token_accepted_on_sessions_route() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/sessions")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    // ===== mika#2360 — GET /api/v1/recurring-tasks =====

    /// Seed one `send_message` recurrence whose `action_config` carries a
    /// sentinel the response must never echo (AC4), plus one recurrence on a
    /// second agent for the `?agent_id=` filter.
    async fn seed_recurring_registry(state: &AppState) {
        state
            .dashboard_db
            .with_db(|db| {
                db.register_agent("other", "Other", "/tmp/other")?;
                let mk = |agent: &str, label: &str| crate::db::NewTask {
                    agent_id: agent.to_string(),
                    team_run_id: None,
                    parent_task_id: None,
                    depth: 0,
                    label: label.to_string(),
                    trigger_type: "recurring".to_string(),
                    cron_expr: Some("0 0 8 * * *".to_string()),
                    event_source: None,
                    event_offset_secs: None,
                    condition_expr: None,
                    next_fire_at: Some("2286-11-20T17:46:39Z".to_string()),
                    timeout_at: None,
                    action_type: "send_message".to_string(),
                    action_config: r#"{"text":"SECRET-MEDICATION-REMINDER"}"#.to_string(),
                    input_context: Some("SECRET-INPUT-CONTEXT".to_string()),
                    created_by_session: None,
                    created_trace_id: None,
                    reference_url: None,
                    source: None,
                    metadata: Some(r#"{"note":"SECRET-METADATA-BLOB"}"#.to_string()),
                    r#type: None,
                    dispatch_class: None,
                };
                db.create_recurring_task_if_absent(mk("mika", "rappel-medicaments"))?
                    .expect("seeded");
                db.create_recurring_task_if_absent(mk("other", "other-recurrence"))?
                    .expect("seeded");
                // A non-recurring row that must never appear (R2).
                let mut cb = mk("mika", "callback-row");
                cb.trigger_type = "callback".to_string();
                cb.cron_expr = None;
                cb.next_fire_at = None;
                db.create_task(&cb)?;
                Ok(())
            })
            .await
            .unwrap();
    }

    async fn get_recurring_registry(
        app: Router,
        uri: &str,
        bearer: Option<&str>,
    ) -> (StatusCode, serde_json::Value) {
        let mut req = Request::builder().uri(uri);
        if let Some(b) = bearer {
            req = req.header("authorization", format!("Bearer {b}"));
        }
        let resp = app.oneshot(req.body(Body::empty()).unwrap()).await.unwrap();
        let status = resp.status();
        let body = axum::body::to_bytes(resp.into_body(), 64 * 1024)
            .await
            .unwrap();
        let json = serde_json::from_slice(&body).unwrap_or(serde_json::Value::Null);
        (status, json)
    }

    #[tokio::test]
    async fn mika2360_recurring_registry_requires_auth() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let (status, _) =
            get_recurring_registry(app.clone(), "/api/v1/recurring-tasks", None).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);

        let (status, _) =
            get_recurring_registry(app, "/api/v1/recurring-tasks", Some("wrong-token")).await;
        assert_eq!(status, StatusCode::UNAUTHORIZED);
    }

    /// AC1 shape + AC4 content: the dashboard token (and the internal token
    /// the gateway carries) read the registry; the JSON carries the label,
    /// never the reminder text.
    #[tokio::test]
    async fn mika2360_recurring_registry_returns_metadata_only() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        seed_recurring_registry(&state).await;
        let app = test_app(state);

        for bearer in ["dashboard-token-secret", "test-token-secret"] {
            let (status, json) =
                get_recurring_registry(app.clone(), "/api/v1/recurring-tasks", Some(bearer)).await;
            assert_eq!(status, StatusCode::OK, "bearer {bearer}");
            assert_eq!(json["total"], 2);
            assert_eq!(json["page"], 1);
            assert_eq!(json["per_page"], 50);
            let data = json["data"].as_array().unwrap();
            assert_eq!(data.len(), 2);
            // Sorted by label NOCASE: other-recurrence < rappel-medicaments.
            assert_eq!(data[0]["label"], "other-recurrence");
            assert_eq!(data[1]["label"], "rappel-medicaments");
            assert_eq!(data[1]["trigger_type"], "recurring");
            assert_eq!(data[1]["action_type"], "send_message");
            assert_eq!(data[1]["cron_expr"], "0 0 8 * * *");
            assert_eq!(data[1]["status"], "recurring_active");
            assert_eq!(data[1]["zombie_veto_active"], false);
            assert!(data[1]["created_at"].is_string());
            assert!(data[1]["updated_at"].is_string());

            let rendered = json.to_string();
            for sentinel in [
                "SECRET-MEDICATION-REMINDER",
                "SECRET-INPUT-CONTEXT",
                "SECRET-METADATA-BLOB",
                "action_config",
                "callback-row",
            ] {
                assert!(
                    !rendered.contains(sentinel),
                    "response must not carry `{sentinel}`: {rendered}"
                );
            }
        }
    }

    #[tokio::test]
    async fn mika2360_recurring_registry_agent_filter_and_pagination() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        seed_recurring_registry(&state).await;
        let app = test_app(state);

        let (status, json) = get_recurring_registry(
            app.clone(),
            "/api/v1/recurring-tasks?agent_id=other",
            Some("dashboard-token-secret"),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(json["total"], 1);
        assert_eq!(json["data"][0]["agent_id"], "other");

        let (status, json) = get_recurring_registry(
            app,
            "/api/v1/recurring-tasks?page=2&per_page=1",
            Some("dashboard-token-secret"),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(json["total"], 2);
        assert_eq!(json["page"], 2);
        assert_eq!(json["per_page"], 1);
        assert_eq!(json["data"].as_array().unwrap().len(), 1);
        assert_eq!(json["data"][0]["label"], "rappel-medicaments");
    }

    #[tokio::test]
    async fn test_dashboard_token_rejected_on_message_route() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Dashboard token should NOT work on /message (internal-only)
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/message")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::from(
                        r#"{"text":"hi","chat_id":123,"channel":"telegram","request_id":"r-dash"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_dashboard_token_rejected_on_task_complete_route() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Dashboard token should NOT work on /tasks/{id}/complete (internal-only)
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/tasks/some-id/complete")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::from(r#"{"result":"done"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_internal_token_accepted_on_api_routes() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Internal token should also work on /api/v1/* routes (superuser)
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_no_token_returns_401_on_api_routes() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/timeline")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_wrong_token_returns_401_on_api_routes() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents")
                    .header("authorization", "Bearer wrong-token")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_agent_sessions_returns_paginated() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents/mika/sessions")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json["total"].is_number());
        assert!(json["data"].is_array());
    }

    #[tokio::test]
    async fn test_agent_audit_returns_paginated() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents/mika/audit")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json["total"].is_number());
        assert!(json["data"].is_array());
    }

    /// mika#2457 U3 — a served agent gets its record, an unknown one gets a
    /// 404 and **never** a computed default.
    ///
    /// Both halves in one call. A test asserting only the 200 would pass over a
    /// route that manufactured a record for any name asked of it, which is the
    /// false green the whole ticket is about: the point of this surface is that
    /// a number it prints was *measured*, so a 404 has to mean "this server has
    /// not resolved that agent" rather than "here is what it would be".
    #[tokio::test]
    async fn mika2457_budget_route_serves_the_record_or_404s() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents/mika/budget")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 8192).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let budget = &json["budget"];
        assert_eq!(budget["agent_id"], "mika");
        assert!(
            budget["http_timeout_secs"].is_number(),
            "le plafond doit être servi"
        );
        assert!(
            budget["http_source"].is_string(),
            "la provenance est la moitié qui tranche les trois mondes — elle doit être servie"
        );
        assert!(
            budget["model_config_key"].is_string(),
            "la clé qu'un opérateur éditerait doit être servie"
        );
        assert!(
            !budget["resolved_at"].as_str().unwrap_or("").is_empty(),
            "un record non daté ne dit pas de quand il est vrai (mika#2457 F3)"
        );

        // Negative control: an agent this server does not serve.
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents/inexistant/budget")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(
            resp.status(),
            StatusCode::NOT_FOUND,
            "un agent non résolu n'a pas de budget « en vigueur » à rapporter, \
             et en inventer un serait le faux vert que U1/U2 existent pour empêcher"
        );
        let body = axum::body::to_bytes(resp.into_body(), 8192).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(
            json["budget"].is_null(),
            "un 404 ne doit porter aucun budget, même par défaut"
        );
    }

    /// mika#2457 U2 — the route serves the record of the **init**, not the disk.
    ///
    /// Same shape and same reason as `agent_state_tier_survives_env_drift`
    /// (mika#1962): the record is *not hot-swappable* by contract, because it
    /// reports the state the agent **runs under**. A route that re-read the
    /// `config.toml` per request would answer "what the disk says now" to a
    /// question about what is in force — and on a host where a service variable
    /// shadows that file, it would answer it wrongly while looking measured.
    ///
    /// **The middle assertion is load-bearing**: without proving the disk
    /// actually moved, a green here would be compatible with a test that never
    /// mutated anything.
    #[tokio::test]
    async fn mika2457_the_route_serves_the_record_of_the_init_not_the_disk() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().to_path_buf();
        std::fs::write(
            home.join("config.toml"),
            "llm_http_timeout_secs = 240\nagent_total_timeout_secs = 900\n",
        )
        .unwrap();

        let state = test_state_full(
            test_settings(),
            mika_common::home::AgentTier::Default,
            home.clone(),
            mika_common::llm::ModelDriftCheck::NotApplicable,
        );
        state.ready.store(true, Ordering::Release);

        // The disk moves AFTER the agent was initialized — the shape of an
        // out-of-repo edit on a running server (mika#2328's measured drift).
        std::fs::write(
            home.join("config.toml"),
            "llm_http_timeout_secs = 111\nagent_total_timeout_secs = 900\n",
        )
        .unwrap();
        assert_eq!(
            mika_common::llm::resolve_llm_budget_record("mika", &home, &home).http_timeout_secs,
            111,
            "le disque doit avoir réellement bougé, sinon ce test ne prouve rien"
        );

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents/mika/budget")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 8192).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(
            json["budget"]["http_timeout_secs"], 240,
            "la route doit servir le record de l'init : un recalcul par requête \
             est le faux vert mika#2304 (afficher ce qui est demandé, pas ce qui tourne)"
        );
    }

    /// **mika#2473 P2 #8** — l'assemblage D1+D2 de `init_agent`, exercé PAR
    /// l'assemblage et non par ses primitives.
    ///
    /// Les six pas — `find_well_known_agent` → `config_toml` → `declared_model`
    /// → `compare` → `emit_model_drift` → `note_config_at_boot` — avaient chacun
    /// leur test vert, et la séquence n'en avait aucun. Intervertir
    /// `global_home` et `agent_home`, ou laisser tomber la note, compile et
    /// laisse tous ces tests verts pendant que D2 surveille un fichier que
    /// personne n'édite.
    ///
    /// Deux termes, et le second est celui qui manquait : le verdict rendu, et
    /// **la note réellement prise sous la bonne clé**. `noted_record_for_test`
    /// lit la carte process-globale par `agent_id` : elle rend `Some` seulement
    /// si l'assemblage a bien noté *cet* agent, avec *ce* record.
    ///
    /// Contrôle négatif porté par la seconde moitié : un agent qui ne déclare
    /// aucun modèle rend `NotApplicable` — et prend **quand même** sa note, ce
    /// qui est la propriété qu'un `return` prématuré dans l'assemblage
    /// casserait sans faire rougir quoi que ce soit d'autre.
    #[test]
    #[serial_test::serial]
    fn mika2473_the_boot_assembly_returns_the_check_and_takes_the_note() {
        use mika_common::llm::config_freshness::{noted_record_for_test, reset_notes_for_test};
        use mika_common::llm::{
            ModelDriftCheck, clean_budget_env, declared_model, resolve_llm_budget_record,
        };

        clean_budget_env();
        reset_notes_for_test();

        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path();
        std::fs::create_dir_all(home.join("agents")).unwrap();
        // kg_docs_roots populated because mika-arch's identity rendering
        // requires absolute corpus paths; the paths need not exist.
        let mut provisioning_settings = Settings::test_defaults();
        provisioning_settings.kg_docs_roots = Some(vec![
            std::path::PathBuf::from("/tmp/test-kg-corpus-a"),
            std::path::PathBuf::from("/tmp/test-kg-corpus-b"),
        ]);
        crate::well_known_agents::provision_well_known_agents(home, &provisioning_settings, false);

        // A real spec, chosen because it declares a model — the arm the guard
        // exists for. A spec that declares none is exercised below.
        let spec = crate::well_known_agents::find_well_known_agent("mika-arch")
            .expect("mika-arch est un agent bien connu");
        let declared = declared_model(spec.config_toml.expect("mika-arch déclare un config.toml"))
            .expect("et ce config.toml déclare un couple lisible");
        let agent_home = mika_common::agent::agent_dir(home, spec.name);
        let record = resolve_llm_budget_record(spec.name, home, &agent_home);

        assert_eq!(
            noted_record_for_test(spec.name),
            None,
            "précondition : aucune note avant l'assemblage, sinon le terme final \
             mesurerait une note d'un autre test"
        );

        let check = establish_model_drift(spec.name, home, &agent_home, &record);
        assert_eq!(
            check,
            ModelDriftCheck::InSync {
                declared_provider: declared.provider.config_prefix().to_string(),
                declared_model: declared.model.clone(),
                declared_model_is_provider_default: declared.model_is_provider_default,
            },
            "un agent fraîchement provisionné tourne sous ce que sa constante déclare"
        );
        assert_eq!(
            noted_record_for_test(spec.name).as_ref(),
            Some(&record),
            "et la note D2 est prise, sous la clé `agent_id` et avec CE record — \
             sans quoi `detect_config_change` reste inerte pour cet agent"
        );

        // Le disque bouge après le boot : c'est la dérive hors dépôt mesurée le
        // 2026-09-15, et l'assemblage doit la rendre, pas seulement la primitive.
        const IMPOSTEUR: &str = "un-modele-que-personne-ne-declare";
        let config_path = agent_home.join("config.toml");
        std::fs::write(
            &config_path,
            format!(
                "llm_provider = \"{}\"\n{} = \"{IMPOSTEUR}\"\n",
                record.provider, record.model_config_key
            ),
        )
        .unwrap();
        // mtime forcé : une réécriture dans la granularité du système de
        // fichiers peut retomber sur l'instant que la note porte, et D2 dirait
        // « rien n'a bougé » d'un fichier qui a bougé — vert, et ne mesurant rien.
        std::fs::File::options()
            .write(true)
            .open(&config_path)
            .unwrap()
            .set_modified(std::time::SystemTime::now() + std::time::Duration::from_secs(120))
            .unwrap();

        // **Le terme qui attrape l'interversion `global_home` / `agent_home`.**
        // La note porte les deux chemins, et `noted_record_for_test` n'en montre
        // aucun : intervertis, l'assemblage compile, le record noté est le même,
        // et D2 surveille le `config.toml` GLOBAL pendant que l'agent édite le
        // sien. Seule une détection réelle sur le fichier de l'agent le dit.
        let finding = mika_common::llm::detect_config_change(spec.name).expect(
            "D2 doit voir l'édition du config.toml DE CET AGENT : une note prise \
             avec les homes intervertis surveille l'autre fichier et se tait",
        );
        assert_eq!(
            finding.model_on_disk, IMPOSTEUR,
            "et elle doit nommer ce que le disque porte maintenant"
        );

        let drifted = resolve_llm_budget_record(spec.name, home, &agent_home);
        match establish_model_drift(spec.name, home, &agent_home, &drifted) {
            ModelDriftCheck::Drift { runtime_model, .. } => {
                assert_eq!(runtime_model, IMPOSTEUR)
            }
            other => panic!("une édition du modèle est une dérive, et rend {other:?}"),
        }

        // L'agent sans constante : `NotApplicable`, ET la note prise quand même.
        let orphan_home = home.join("agents").join("un-agent-sans-constante");
        std::fs::create_dir_all(&orphan_home).unwrap();
        std::fs::write(orphan_home.join("config.toml"), "llm_max_tokens = 4096\n").unwrap();
        let orphan_record =
            resolve_llm_budget_record("un-agent-sans-constante", home, &orphan_home);
        assert_eq!(
            establish_model_drift(
                "un-agent-sans-constante",
                home,
                &orphan_home,
                &orphan_record
            ),
            ModelDriftCheck::NotApplicable,
            "rien n'a été déclaré, donc rien n'a été comparé — et le dire est \
             autre chose que dire « en phase »"
        );
        assert_eq!(
            noted_record_for_test("un-agent-sans-constante").as_ref(),
            Some(&orphan_record),
            "mais D2 surveille cet agent comme les autres : un `return` anticipé \
             sur le bras `NotApplicable` le rendrait aveugle en silence"
        );

        reset_notes_for_test();
        clean_budget_env();
    }

    /// mika#2473 U3 / R6, AC4 — la route rend le sibling `model_drift` à côté du
    /// record, et le gèle comme elle gèle le record.
    ///
    /// Trois arms de sérialisation, puis **le bras de gel**, sans lequel la
    /// seconde moitié d'AC4 ne serait attestée par rien :
    /// `mika2457_the_route_serves_the_record_of_the_init_not_the_disk` fait déjà
    /// ce geste pour le record, mais il n'indexe que
    /// `json["budget"]["http_timeout_secs"]` — il ne peut rien dire du sibling,
    /// et le laisser l'attester serait un vert emprunté.
    ///
    /// **L'assertion du milieu est porteuse** : sans prouver que le disque a
    /// réellement bougé, un vert ici serait compatible avec un test qui n'a rien
    /// muté. Neutraliser le terme — réécrire le `config.toml` à l'identique —
    /// fait rougir cette assertion-là et non la finale, ce qui est exactement ce
    /// qu'on lui demande de distinguer.
    #[tokio::test]
    async fn mika2473_the_budget_route_serves_the_drift_beside_the_record() {
        async fn budget_json(state: AppState) -> serde_json::Value {
            state.ready.store(true, Ordering::Release);
            let resp = test_app(state)
                .oneshot(
                    Request::builder()
                        .uri("/api/v1/agents/mika/budget")
                        .header("authorization", "Bearer test-token-secret")
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::OK);
            let body = axum::body::to_bytes(resp.into_body(), 8192).await.unwrap();
            serde_json::from_slice(&body).unwrap()
        }

        let drift = mika_common::llm::ModelDriftCheck::Drift {
            declared_provider: "openrouter".to_string(),
            declared_model: "moonshotai/kimi-k2.5".to_string(),
            runtime_provider: "openrouter".to_string(),
            runtime_model: "moonshotai/kimi-k3".to_string(),
            runtime_model_source: "agent_config".to_string(),
            runtime_provider_source: "agent_config".to_string(),
            model_config_key: "openrouter_model".to_string(),
            declared_model_is_provider_default: false,
        };

        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().to_path_buf();
        std::fs::write(
            home.join("config.toml"),
            "llm_provider = \"openrouter\"\nopenrouter_model = \"moonshotai/kimi-k3\"\n",
        )
        .unwrap();

        let state = test_state_full(
            test_settings(),
            mika_common::home::AgentTier::Default,
            home.clone(),
            drift.clone(),
        );
        let json = budget_json(state).await;
        assert_eq!(
            json["model_drift"]["status"], "drift",
            "la route doit rendre le statut de la dérive à côté du record"
        );
        assert_eq!(
            json["model_drift"]["declared_model"], "moonshotai/kimi-k2.5",
            "les deux modèles doivent être présents : sans le déclaré, la ligne \
             dit qu'il y a dérive sans dire par rapport à quoi"
        );
        assert_eq!(json["model_drift"]["runtime_model"], "moonshotai/kimi-k3");
        assert_eq!(
            json["model_drift"]["model_config_key"], "openrouter_model",
            "la clé qu'un opérateur éditerait est la moitié actionnable du sibling"
        );
        assert!(
            json["budget"]["model"].is_string(),
            "le record reste servi tel quel : le sibling s'ajoute, il ne remplace rien"
        );

        // `not_applicable` — un agent qui ne déclare rien. Un mot distinct, pas
        // un `in_sync` silencieux : répondre « en phase » d'une comparaison qui
        // n'a jamais eu lieu est une fausse affirmation faite avec autorité.
        let tmp_na = tempfile::tempdir().unwrap();
        let json_na = budget_json(test_state_full(
            test_settings(),
            mika_common::home::AgentTier::Default,
            tmp_na.path().to_path_buf(),
            mika_common::llm::ModelDriftCheck::NotApplicable,
        ))
        .await;
        assert_eq!(json_na["model_drift"]["status"], "not_applicable");

        // 404 : ni budget ni dérive. Un agent que ce process ne sert pas n'a
        // aucune dérive MESURÉE, et `not_applicable` y serait une réponse à une
        // question que personne n'a posée.
        let state_404 = test_state_full(
            test_settings(),
            mika_common::home::AgentTier::Default,
            tempfile::tempdir().unwrap().path().to_path_buf(),
            drift.clone(),
        );
        state_404.ready.store(true, Ordering::Release);
        let resp = test_app(state_404)
            .oneshot(
                Request::builder()
                    .uri("/api/v1/agents/inexistant/budget")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let body = axum::body::to_bytes(resp.into_body(), 8192).await.unwrap();
        let json_404: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(json_404["budget"].is_null(), "404 inchangé : aucun budget");
        assert!(
            json_404["model_drift"].is_null(),
            "404 inchangé : aucune dérive, même `not_applicable`"
        );

        // ---- Le bras de gel (AC4, seconde moitié) ----
        let state = test_state_full(
            test_settings(),
            mika_common::home::AgentTier::Default,
            home.clone(),
            drift,
        );
        state.ready.store(true, Ordering::Release);

        // Le disque bouge APRÈS la construction de l'état — la forme d'une
        // édition hors dépôt sur un serveur qui tourne.
        std::fs::write(
            home.join("config.toml"),
            "llm_provider = \"openrouter\"\nopenrouter_model = \"moonshotai/kimi-k2.5\"\n",
        )
        .unwrap();
        assert_eq!(
            mika_common::llm::resolve_llm_budget_record("mika", &home, &home).model,
            "moonshotai/kimi-k2.5",
            "le disque doit avoir réellement bougé — et il porte désormais le \
             modèle DÉCLARÉ, donc une route qui recomparait rendrait `in_sync`"
        );

        let after = budget_json(state).await;
        assert_eq!(
            after["model_drift"], json["model_drift"],
            "la route sert la dérive établie à l'init, pas celle que le disque \
             porte à l'instant de la requête : une re-comparaison ici lirait \
             l'environnement du LECTEUR et rendrait `in_sync` sur un agent qui \
             tourne toujours sous l'autre modèle"
        );
    }

    // ===== Dashboard toggle endpoint tests =====

    #[tokio::test]
    async fn test_dashboard_status_returns_200() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/dashboard/status")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        // Should have enabled, has_assets, has_token fields
        assert!(json.get("enabled").is_some());
        assert!(json.get("has_assets").is_some());
        assert!(json.get("has_token").is_some());
    }

    #[tokio::test]
    async fn test_dashboard_enable_returns_200() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/dashboard/enable")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_dashboard_disable_returns_200() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/dashboard/disable")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_dashboard_toggle_with_dashboard_token() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Dashboard token should work on toggle endpoints
        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/dashboard/status")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn test_dashboard_toggle_without_token_returns_401() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/dashboard/status")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_dashboard_enable_toggles_state() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        // Start disabled
        assert!(!state.dashboard_enabled.load(Ordering::Relaxed));

        let app = test_app(state.clone());

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/dashboard/enable")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        assert!(state.dashboard_enabled.load(Ordering::Relaxed));
    }

    // ===== Rewind route tests (after restructuring into nested group) =====

    #[tokio::test]
    async fn test_rewind_preview_returns_401_without_token() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/rewind/preview")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"session_id":"test","count":1}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // Without token → 401 (not 404, proving the route exists)
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn test_rewind_routes_accept_internal_token() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Send a valid rewind resolve request — auth should pass (not 401).
        // The handler returns 404 "No exchanges found" because the session is empty,
        // which proves the route IS matched and auth IS accepted.
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/rewind/resolve")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"session_id":"test-session","count":1}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // Not 401 — auth passed
        assert_ne!(resp.status(), StatusCode::UNAUTHORIZED);
        // The handler returns 404 "No exchanges found" (not a routing 404)
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(
            json["error"].as_str().unwrap().contains("No exchanges"),
            "expected handler-level 404, got: {}",
            json
        );
    }

    #[tokio::test]
    async fn test_rewind_rejects_dashboard_token() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Dashboard token should NOT work on rewind routes (internal-only)
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/rewind/preview")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::from(r#"{"session_id":"test","count":1}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    // ===== Routes de session (mika#1727 V2d-1a) =====

    #[tokio::test]
    async fn mika1727_sans_jeton_la_porte_de_session_rend_401() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // 401 et non 404 : la route existe bien, c'est la porte qui refuse.
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn mika1727_le_jeton_du_tableau_de_bord_est_refuse() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Le `GET /sessions` voisin accepte ce jeton ; le POST non : ouvrir une
        // session écrit une ligne.
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn mika1727_un_agent_non_singleton_recoit_une_session_neuve() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["canonical"], serde_json::Value::Bool(false));
        let session_id = json["session_id"].as_str().unwrap().to_string();
        assert!(!session_id.is_empty());

        // La lecture en base EST le test : un identifiant rendu sans sa ligne
        // est exactement le défaut que la route ferme.
        let session = db
            .get_session(&session_id)
            .await
            .unwrap()
            .expect("la ligne de session doit exister en base");
        assert_eq!(session.agent_id, "mika");
        assert_eq!(session.channel_type, "cli");
    }

    #[tokio::test]
    async fn mika1727_un_agent_inconnu_rend_404_sans_ecrire() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        let app = test_app(state);

        // Un couple avant/après, et non `== 0` : ce qui est mesuré est qu'un
        // 404 n'écrit rien, pas que la base était vide au départ.
        let avant = db
            .count_sessions(None, None, None, None, None, None)
            .await
            .unwrap();

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"agent-inexistant-1727"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(!json["error"].as_str().unwrap().is_empty());

        let apres = db
            .count_sessions(None, None, None, None, None, None)
            .await
            .unwrap();
        assert_eq!(avant, apres);
    }

    /// Un état dont l'agent `mika` est singleton (mika#1401). Même geste que
    /// `mika2671_b2_state` : la `DashMap` détient seule l'`Arc`, donc
    /// `Arc::get_mut` réussit tant qu'aucun clone n'en est sorti.
    fn mika1727_state_singleton(canonical: &str) -> AppState {
        let state = test_state();
        {
            let mut entry = state.agents.get_mut("mika").unwrap();
            Arc::get_mut(entry.value_mut())
                .expect("AgentState détenu par la seule table")
                .canonical_session_id = Some(canonical.to_string());
        }
        state
    }

    #[tokio::test]
    async fn mika1727_un_agent_singleton_recoit_toujours_sa_session_canonique() {
        let state = mika1727_state_singleton("canonical-mika-1727");
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        let app = test_app(state);

        async fn ouvrir(app: &Router) -> serde_json::Value {
            let resp = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method("POST")
                        .uri("/api/v1/sessions")
                        .header("content-type", "application/json")
                        .header("authorization", "Bearer test-token-secret")
                        .body(Body::from(r#"{"agent":"mika"}"#))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(resp.status(), StatusCode::OK);
            let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
            serde_json::from_slice(&body).unwrap()
        }

        // Un couple avant/après, comme pour le 404 : la base du harnais porte
        // déjà des sessions pour `mika`, donc ce qui se mesure est le nombre de
        // lignes que les deux appels créent, pas le total.
        let avant = db
            .count_sessions(Some("mika".to_string()), None, None, None, None, None)
            .await
            .unwrap();

        let premier = ouvrir(&app).await;
        let second = ouvrir(&app).await;

        assert_eq!(premier["canonical"], serde_json::Value::Bool(true));
        assert_eq!(second["canonical"], serde_json::Value::Bool(true));
        assert_eq!(premier["session_id"], second["session_id"]);

        // Une seule ligne née des deux appels : le second n'a rien fabriqué de
        // plus, parce qu'une session canonique ne se remplace pas.
        let apres = db
            .count_sessions(Some("mika".to_string()), None, None, None, None, None)
            .await
            .unwrap();
        assert_eq!(apres, avant + 1);
    }

    // ===== Clôture de session (mika#1727 V2d-1b) =====

    #[tokio::test]
    async fn mika1727_sans_jeton_la_cloture_de_session_rend_401() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions/sess-1727-401/end")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // 401 et non 404 : la route existe bien, c'est la porte qui refuse.
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn mika1727_le_jeton_du_tableau_de_bord_est_refuse_a_la_cloture() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Le `GET /sessions/{id}` voisin accepte ce jeton ; la clôture non :
        // poser un `ended_at` écrit une ligne.
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions/sess-1727-dash/end")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn mika1727_une_session_de_lagent_se_clot() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        db.create_session("sess-1727-a", "mika", "cli")
            .await
            .unwrap();
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions/sess-1727-a/end")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["ended"], serde_json::Value::Bool(true));
        assert_eq!(json["canonical"], serde_json::Value::Bool(false));

        // La lecture de la ligne EST le test : un 200 qui n'aurait rien écrit
        // laisserait la TUI croire la session close alors qu'elle reste ouverte.
        let session = db
            .get_session("sess-1727-a")
            .await
            .unwrap()
            .expect("la ligne de session doit exister en base");
        assert!(session.ended_at.is_some());
    }

    #[tokio::test]
    async fn mika1727_une_session_inconnue_rend_404() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        let app = test_app(state);

        // Un couple avant/après, et non `== 0` : la base du harnais porte déjà
        // des sessions, donc une assertion à zéro mesurerait la vacuité du banc
        // plutôt que l'absence d'écriture.
        let avant = db
            .count_sessions(None, None, None, None, None, None)
            .await
            .unwrap();

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions/sess-1727-jamais-ecrite/end")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(!json["error"].as_str().unwrap().is_empty());

        let apres = db
            .count_sessions(None, None, None, None, None, None)
            .await
            .unwrap();
        assert_eq!(avant, apres);
    }

    #[tokio::test]
    async fn mika1727_une_session_dun_autre_agent_rend_404_et_reste_ouverte() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        // `create_session` prend l'`agent_id` en paramètre : une session d'un
        // autre agent s'écrit depuis la poignée de `mika`, sans provisionner un
        // second agent — ce qui est exactement la raison d'être du contrôle
        // d'appartenance, la base étant unique par conteneur. La ligne `agents`
        // est due à la clé étrangère de `sessions.agent_id` ; elle n'entre pas
        // dans l'`AppState`, donc cet agent reste inconnu de `resolve_agent` —
        // ce qui est exactement le banc voulu.
        db.register_agent("autre-agent-1727", "Autre 1727", "")
            .await
            .unwrap();
        db.create_session("sess-1727-b", "autre-agent-1727", "cli")
            .await
            .unwrap();
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions/sess-1727-b/end")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // Le couple des deux assertions EST la propriété : le 404 seul
        // laisserait passer une clôture silencieuse, et l'`ended_at` seul
        // laisserait passer un 403 bavard qui dirait à l'appelant que la session
        // existe chez quelqu'un d'autre.
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let session = db
            .get_session("sess-1727-b")
            .await
            .unwrap()
            .expect("la session de l'autre agent doit rester en base");
        assert!(session.ended_at.is_none());
    }

    #[tokio::test]
    async fn mika1727_la_session_canonique_ne_se_clot_jamais() {
        let state = mika1727_state_singleton("canonical-mika-1727");
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();
        let app = test_app(state);

        // La session naît **par la route de V2d-1a** plutôt que par
        // `get_or_create_canonical_session` : c'est le chemin que le client
        // suivra en V2d-4, et le faire ainsi atteste au passage que les deux
        // routes du vol V2d parlent du même identifiant.
        let resp = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/sessions")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let canonical_id = json["session_id"].as_str().unwrap().to_string();

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("/api/v1/sessions/{canonical_id}/end"))
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // 200 et non une erreur : le client lit `ended: false` comme un fait sur
        // la nature de la session, pas comme un refus.
        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["ended"], serde_json::Value::Bool(false));
        assert_eq!(json["canonical"], serde_json::Value::Bool(true));

        let session = db
            .get_session(&canonical_id)
            .await
            .unwrap()
            .expect("la session canonique doit exister en base");
        assert!(session.ended_at.is_none(), "mika#1401 : elle reste ouverte");
    }

    // ===== Compaction (mika#1727 V2d-2) =====

    use mika_common::llm::mock::{MockLlmProvider, text_response};

    /// Un `AppState` dont l'agent `mika` fait tourner le mock fourni. Le mock est
    /// posé sur l'`AgentState` et non sur `AppState.llm` : la route lit
    /// `agent_state.llm`, et c'est exactement la distinction que ce vol existe
    /// pour tenir — un mock posé à côté laisserait passer le défaut corrigé.
    pub(super) fn mika1727_state_compact(mock: Arc<MockLlmProvider>) -> AppState {
        let state = test_state();
        {
            let mut entry = state.agents.get_mut("mika").unwrap();
            Arc::get_mut(entry.value_mut())
                .expect("AgentState détenu par la seule table")
                .llm = mock;
        }
        state
    }

    /// `n` messages pour l'agent. La session est créée d'abord : `messages`
    /// porte `session_id TEXT NOT NULL REFERENCES sessions(id)`, et sans elle
    /// l'insertion rend `FOREIGN KEY constraint failed` (787). Ce que la route
    /// compte reste pourtant l'agent et non la session — `count_messages` est
    /// restreint à `agent_id` et ne joint aucune table de session.
    async fn mika1727_seed_messages(db: &AsyncDatabase, n: usize) {
        db.create_session("sess-compact-1727", db.agent_id(), "cli")
            .await
            .unwrap();
        for i in 0..n {
            db.save_message("sess-compact-1727", "user", &format!("message {i}"), None)
                .await
                .unwrap();
        }
    }

    #[tokio::test]
    async fn mika1727_sans_jeton_la_compaction_rend_401() {
        let state = test_state();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        // 401 et non 404 : la route existe bien, c'est la porte qui refuse.
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn mika1727_le_jeton_du_tableau_de_bord_est_refuse_a_la_compaction() {
        let state = test_state_with_dashboard_token();
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        // Compacter remplace des lignes de messages par une ligne de résumé :
        // c'est une mutation, et le jeton d'observabilité n'y donne pas droit.
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer dashboard-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn mika1727_un_agent_inconnu_rend_404_sans_appeler_le_llm() {
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses(vec![text_response("résumé")])
                .build(),
        );
        let state = mika1727_state_compact(mock.clone());
        state.ready.store(true, Ordering::Release);
        let app = test_app(state);

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"agent-inexistant-1727"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(!json["error"].as_str().unwrap().is_empty());

        // Le mock est celui de `mika`, pas celui de l'agent demandé — qui n'a pas
        // d'existence. Ce qu'il mesure est qu'un 404 se décide avant tout appel.
        assert_eq!(mock.calls_made(), 0);
    }

    #[tokio::test]
    async fn mika1727_un_agent_occupe_rend_409_sans_appeler_le_llm() {
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses(vec![text_response("résumé")])
                .build(),
        );
        let state = mika1727_state_compact(mock.clone());
        state.ready.store(true, Ordering::Release);

        // L'`Arc` du verrou est cloné **avant** que `test_app` consomme l'état.
        let agent_lock = state.agents.get("mika").unwrap().agent_lock.clone();
        let app = test_app(state);

        // Variable nommée : un `let _ =` relâcherait le verrou sur place et le
        // test passerait en mesurant le contraire de ce qu'il annonce.
        let _occupe = agent_lock
            .try_lock_owned()
            .expect("le verrou est libre au départ");

        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::CONFLICT);
        assert_eq!(mock.calls_made(), 0);
    }

    #[tokio::test]
    async fn mika1727_sous_le_seuil_la_route_ne_compacte_pas() {
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses(vec![text_response("résumé")])
                .build(),
        );
        let state = mika1727_state_compact(mock.clone());
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();

        // Le rang **exact** du seuil, parce que la comparaison est un `<=` : la
        // route et `compaction.rs` doivent répondre pareil sur ce rang-là, et
        // c'est le seul que ni l'un ni l'autre ne traite comme un intérieur.
        let seuil = crate::compaction::COMPACTION_THRESHOLD;
        mika1727_seed_messages(&db, seuil).await;
        let avant = db.count_messages().await.unwrap();

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["compacted"], serde_json::Value::Bool(false));
        assert_eq!(json["messages"], serde_json::json!(avant));

        assert_eq!(mock.calls_made(), 0, "aucun appel au LLM sous le seuil");

        // Un couple avant/après, et non un `== 50` : ce qui est mesuré est que
        // la route n'a rien touché, pas que la base contenait un nombre connu.
        assert_eq!(db.count_messages().await.unwrap(), avant);
    }

    #[tokio::test]
    async fn mika1727_au_dela_du_seuil_la_route_compacte_avec_le_llm_de_lagent() {
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses(vec![text_response(
                    "Fact: la conversation a été condensée.",
                )])
                .build(),
        );
        let state = mika1727_state_compact(mock.clone());
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();

        mika1727_seed_messages(&db, crate::compaction::COMPACTION_THRESHOLD + 1).await;
        let avant = db.count_messages().await.unwrap();

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::OK);
        let body = axum::body::to_bytes(resp.into_body(), 4096).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["compacted"], serde_json::Value::Bool(true));
        assert_eq!(json["messages"], serde_json::json!(avant));

        // Le compte **d'avant** dans l'issue, et le mock de l'`AgentState` appelé
        // une fois : c'est tout l'objet du vol. Un appel par le LLM de la TUI
        // laisserait ce compteur à zéro tout en condensant quand même.
        assert_eq!(mock.calls_made(), 1, "le LLM de l'agent, une fois");

        let resume = db.load_conversation_summary().await.unwrap();
        assert!(resume.is_some(), "une ligne summary existe en base");
        assert!(
            db.count_messages().await.unwrap() < avant,
            "le compte a baissé"
        );
    }

    #[tokio::test]
    async fn mika1727_une_erreur_du_llm_rend_500_sans_toucher_au_compte() {
        let mock = Arc::new(
            MockLlmProvider::builder()
                .error(mika_common::llm::LlmError::ProviderError(
                    "fournisseur à bout".to_string(),
                ))
                .build(),
        );
        let state = mika1727_state_compact(mock.clone());
        state.ready.store(true, Ordering::Release);
        let db = state.agents.get("mika").unwrap().db.clone();

        mika1727_seed_messages(&db, crate::compaction::COMPACTION_THRESHOLD + 1).await;
        let avant = db.count_messages().await.unwrap();

        let app = test_app(state);
        let resp = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/compact")
                    .header("content-type", "application/json")
                    .header("authorization", "Bearer test-token-secret")
                    .body(Body::from(r#"{"agent":"mika"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(resp.status(), StatusCode::INTERNAL_SERVER_ERROR);

        // Rien n'a été écrit, et ce n'est pas une garde de la route : l'appel au
        // LLM arrive **avant** `replace_with_summary` dans `maybe_compact`, donc
        // l'échec laisse l'historique entier. Le test l'atteste plutôt que de le
        // supposer — si cet ordre changeait, un 500 pourrait perdre des messages.
        assert_eq!(db.count_messages().await.unwrap(), avant);
    }

    // ---- mika#2671 phase B2 — tête périmée au tour de revue ----------------

    /// Un état d'agent dont le LLM compte ses appels. Assez de réponses EndTurn
    /// pour qu'un tour qui tourne n'épuise jamais le bouchon (gardes de
    /// re-prompt comprises).
    fn mika2671_b2_state() -> (AppState, Arc<mika_common::llm::mock::MockLlmProvider>) {
        use mika_common::llm::mock::{MockLlmProvider, text_response};
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses((0..8).map(|_| text_response("Revue faite.")).collect())
                .build(),
        );
        let state = test_state();
        {
            let mut entry = state.agents.get_mut("mika").unwrap();
            Arc::get_mut(entry.value_mut())
                .expect("AgentState détenu par la seule table")
                .llm = mock.clone();
        }
        (state, mock)
    }

    async fn mika2671_b2_run(state: &AppState, rid: &str) {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let lock = agent_state.agent_lock.clone().lock_owned().await;
        let req = super::types::MessageRequest {
            text: MIKA2671_SYNC.to_string(),
            chat_id: None,
            channel: "github".to_string(),
            request_id: rid.to_string(),
            agent: "mika".to_string(),
            images: None,
        };
        tokio::time::timeout(
            std::time::Duration::from_secs(60),
            handlers::run_agent_for_message(state, &agent_state, req, Vec::new(), lock),
        )
        .await
        .expect("le tour doit se terminer");
    }

    async fn mika2671_b2_started_rows(state: &AppState, rid: &str) -> usize {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        agent_state
            .db
            .get_audit_event_rows_by_tool_name(crate::qa_head_supersession::SYNC_OBSERVED_TOOL)
            .await
            .unwrap()
            .into_iter()
            .filter(|(_, _, after, reasoning)| {
                after.is_none() && reasoning.as_deref() == Some(&format!("request_id={rid}"))
            })
            .count()
    }

    async fn mika2671_b2_hold(state: &AppState, rid: &str) {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        agent_state
            .db
            .log_audit_event(
                "system",
                crate::qa_head_supersession::SYNC_OBSERVED_TOOL,
                "pr:senara-solutions/mika#2659",
                Some(MIKA2671_SYNC),
                Some(sync_debounce::HELD_STAGE),
                Some(&sync_debounce::request_marker(rid)),
                None,
            )
            .await
            .unwrap();
    }

    /// AC2 de bout en bout — A retenu, puis B retenu : le tour d'A ne paie
    /// AUCUN appel LLM et n'écrit aucune ligne de tour démarré.
    #[tokio::test]
    async fn mika2671_b2_tete_perimee_aucun_appel_llm() {
        let (state, mock) = mika2671_b2_state();
        mika2671_b2_hold(&state, "A").await;
        mika2671_b2_hold(&state, "B").await;

        mika2671_b2_run(&state, "A").await;

        assert_eq!(
            mock.calls_made(),
            0,
            "aucun appel LLM sur une tête remplacée"
        );
        assert_eq!(mika2671_b2_started_rows(&state, "A").await, 0);
    }

    /// AC2 contrôle négatif — tête courante (B, la dernière retenue) : le tour
    /// tourne comme avant, et sa ligne de tour démarré est écrite.
    #[tokio::test]
    async fn mika2671_b2_tete_courante_comportement_inchange() {
        let (state, mock) = mika2671_b2_state();
        mika2671_b2_hold(&state, "A").await;
        mika2671_b2_hold(&state, "B").await;

        mika2671_b2_run(&state, "B").await;

        assert!(mock.calls_made() >= 1, "le tour de revue doit tourner");
        assert_eq!(mika2671_b2_started_rows(&state, "B").await, 1);
    }

    // ---- mika#2675 phase 1 — pré-filtre déterministe ----------------------
    //
    // Chaque test fait tourner `run_agent_for_message` sur le texte tel que le
    // gateway le délivre, et lit le compteur du LLM bouchonné. Le jeton GitHub
    // est retiré explicitement : `Settings::load` lit le `MIKA_*` du processus,
    // et un `MIKA_GITHUB_TOKEN` exporté ferait lancer un `gh` réel aux handlers.
    //
    // **Tout test qui passe par `mika2675_run`/`mika2675_run_on` porte
    // `#[serial_test::serial]`** (mika#2680). Deux états process-globaux le
    // rendent nécessaire, et l'annotation doit couvrir les POISONNEURS autant
    // que les lecteurs — un lecteur seul à être annoté laisse la course
    // entière ouverte, `#[serial]` ne sérialisant que contre ses propres
    // porteurs (`test_utils.rs` § `install_capturing_subscriber`) :
    //
    // 1. `MIKA_WEBHOOK_PREFILTER`, que `prefilter_enabled()` lit dans
    //    l'environnement du processus et que le test AC5 de mika#2680 pose le
    //    temps d'un tour. Un voisin qui attend un ÉCART pendant cette fenêtre
    //    voit le pré-filtre désarmé et son tour avoir lieu.
    // 2. L'`Interest` du callsite `webhook_turn_charged`, figé par le
    //    dispatcher du thread qui l'enregistre le PREMIER. Un voisin qui
    //    l'atteint sans abonné l'éteint globalement, et la capture des tests
    //    mika#2680 rend 0.
    //
    // Mesuré sur la tête `6ba0762d` de la PR #2705, job `Check` : quatre
    // échecs, un par état, les deux formes présentes. Les tests qui exercent
    // la porte (`skip_turn`) directement sont hors de cette contrainte — ils
    // reçoivent `enabled` en paramètre et n'atteignent aucun callsite capturé.

    fn mika2675_state() -> (AppState, Arc<mika_common::llm::mock::MockLlmProvider>) {
        use mika_common::llm::mock::{MockLlmProvider, text_response};
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses((0..8).map(|_| text_response("Noted.")).collect())
                .build(),
        );
        let mut settings = test_settings();
        settings.github_token = None;
        let state = test_state_with_settings(settings);
        {
            let mut entry = state.agents.get_mut("mika").unwrap();
            assert!(
                entry.value().github_app.is_none(),
                "aucune App GitHub en test"
            );
            Arc::get_mut(entry.value_mut())
                .expect("AgentState détenu par la seule table")
                .llm = mock.clone();
        }
        (state, mock)
    }

    /// Fait tourner un événement ; rend le nombre d'appels LLM.
    async fn mika2675_run(text: &str) -> (usize, usize) {
        let (state, mock) = mika2675_state();
        mika2675_run_on(&state, text).await;
        let skipped = mika2675_skipped_rows(&state).await;
        (mock.calls_made(), skipped)
    }

    async fn mika2675_run_on(state: &AppState, text: &str) {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        let lock = agent_state.agent_lock.clone().lock_owned().await;
        let req = super::types::MessageRequest {
            text: text.to_string(),
            chat_id: None,
            channel: "github".to_string(),
            request_id: "rid-2675".to_string(),
            agent: "mika".to_string(),
            images: None,
        };
        tokio::time::timeout(
            std::time::Duration::from_secs(60),
            handlers::run_agent_for_message(state, &agent_state, req, Vec::new(), lock),
        )
        .await
        .expect("le tour doit se terminer");
    }

    async fn mika2675_skipped_rows(state: &AppState) -> usize {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        agent_state
            .db
            .get_audit_event_rows_by_tool_name(webhook_prefilter::PREFILTER_SKIPPED_TOOL)
            .await
            .unwrap()
            .len()
    }

    /// Une tâche manuelle active portant `claude_pilot.branch` / `.pr_url`.
    async fn mika2675_seed_task(state: &AppState, metadata: &str) {
        let db = state.agents.get("mika").unwrap().value().db.clone();
        db.create_task(crate::db::NewTask {
            agent_id: db.agent_id.clone(),
            team_run_id: None,
            parent_task_id: None,
            depth: 0,
            label: "self-dev".to_string(),
            trigger_type: "manual".to_string(),
            cron_expr: None,
            event_source: None,
            event_offset_secs: None,
            condition_expr: None,
            next_fire_at: None,
            timeout_at: None,
            action_type: "none".to_string(),
            action_config: "{}".to_string(),
            input_context: None,
            created_by_session: None,
            created_trace_id: None,
            reference_url: None,
            source: Some("self_dev".to_string()),
            metadata: Some(metadata.to_string()),
            r#type: None,
            dispatch_class: None,
        })
        .await
        .unwrap();
    }

    const MIKA2675_GREEN_MAIN: &str =
        "[GitHub] Check suite success on senara-solutions/mika (branch: main)";
    const MIKA2675_INERT_LABEL: &str = "[GitHub] Issue labeled p1-important on senara-solutions/mika#2675 — fix(webhooks): pré-filtre déterministe\nhttps://github.com/senara-solutions/mika/issues/2675\nLabeled by: @samidarko";

    /// AC1(a) — `check_suite` verte sur `main`, sans tâche : zéro appel LLM.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_a_check_suite_verte_sur_main_aucun_appel_llm() {
        assert_eq!(mika2675_run(MIKA2675_GREEN_MAIN).await, (0, 1));
    }

    /// AC1(d) — label inerte : zéro appel LLM.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_d_label_inerte_aucun_appel_llm() {
        assert_eq!(mika2675_run(MIKA2675_INERT_LABEL).await, (0, 1));
    }

    /// AC1(a), terme « sans tâche active liée à la branche » : avec une tâche,
    /// le tour a lieu.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_a_tache_active_sur_la_branche_le_tour_a_lieu() {
        let (state, mock) = mika2675_state();
        mika2675_seed_task(&state, r#"{"claude_pilot":{"branch":"main"}}"#).await;
        mika2675_run_on(&state, MIKA2675_GREEN_MAIN).await;
        assert!(mock.calls_made() >= 1);
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    /// AC1(a)/(d), terme « texte intact » : un handler qui a touché le texte
    /// garde le tour. Exercé sur la porte, le texte touché n'étant pas
    /// atteignable sans jeton GitHub.
    #[tokio::test]
    async fn mika2675_texte_touche_par_un_handler_le_tour_a_lieu() {
        use webhook_prefilter::{Gate, Release};
        let (state, _) = mika2675_state();
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let live = webhook_prefilter::LiveState {
            db: &db,
            github_token: None,
            request_id: "r",
            // Aucun de ces textes n'est de la population de (h) : le champ
            // existe depuis mika#2854, et `None` s'y comporte comme une panne
            // (fail-open), jamais comme une note.
            llm: None,
            // Idem : aucun n'est une fermeture, donc l'instantané d'AC4 n'a
            // pas de sujet.
            closure_snapshot: &webhook_prefilter::ClosureSnapshot::NotAClosure,
        };
        for text in [MIKA2675_GREEN_MAIN, MIKA2675_INERT_LABEL] {
            assert_eq!(
                webhook_prefilter::skip_turn(&db, &live, text, mika2675_touched(true), "r", true)
                    .await,
                Gate::Charged(Release::TextTouched),
                "{text}"
            );
            assert_eq!(
                webhook_prefilter::skip_turn(&db, &live, text, mika2675_touched(false), "r", true)
                    .await,
                Gate::Skipped,
                "{text}"
            );
        }
    }

    fn mika2675_touched(touched: bool) -> webhook_prefilter::Touched {
        webhook_prefilter::Touched {
            by_any_handler: touched,
            after_verdict_handler: touched,
            outside_ci_success_handler: touched,
            outside_ci_failure_handler: touched,
        }
    }

    /// AC4 — désarmé, rien n'est filtré.
    #[tokio::test]
    async fn mika2675_interrupteur_desarme_rien_nest_filtre() {
        use webhook_prefilter::{Gate, Release};
        let (state, _) = mika2675_state();
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let live = webhook_prefilter::LiveState {
            db: &db,
            github_token: None,
            request_id: "r",
            // Aucun de ces textes n'est de la population de (h) : le champ
            // existe depuis mika#2854, et `None` s'y comporte comme une panne
            // (fail-open), jamais comme une note.
            llm: None,
            // Idem : aucun n'est une fermeture, donc l'instantané d'AC4 n'a
            // pas de sujet.
            closure_snapshot: &webhook_prefilter::ClosureSnapshot::NotAClosure,
        };
        let hold = webhook_prefilter::tests::review(
            "commented",
            "mika-platform-qa",
            "VERDICT: hold[review]",
        );
        for text in [MIKA2675_GREEN_MAIN, MIKA2675_INERT_LABEL, hold.as_str()] {
            assert_eq!(
                webhook_prefilter::skip_turn(&db, &live, text, mika2675_touched(false), "r", false)
                    .await,
                Gate::Charged(Release::SwitchDisarmed),
                "{text}"
            );
        }
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    /// AC2 et mutations — contrôles négatifs : chaque événement légitime, et
    /// chaque terme de (a)/(d) rendu faux, déclenche le tour LLM.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_evenements_legitimes_le_tour_a_lieu() {
        let pr = "senara-solutions/mika#2680 — fix(x): y (branch: fix/2675/x)\nhttps://github.com/senara-solutions/mika/pull/2680";
        let cases = [
            format!("[GitHub] PR opened: {pr}\n\ncorps"),
            format!("[GitHub] PR synchronize: {pr}"),
            format!("[GitHub] PR ready_for_review: {pr}"),
            format!("[GitHub] PR review_requested: {pr}\nRequested reviewer: @mika-platform-qa"),
            // Les deux `PR closed` sont sortis de cette liste avec mika#2680 :
            // AC2 de mika#2675 les tenait légitimes PAR PRINCIPE, la classe (e)
            // les mesure à n=2 (193 k puis 279 k tokens pour un tour sans
            // tâche). Ils ont leurs propres tests, de part et d'autre de la
            // seule chose qui les sépare désormais — une tâche de boucle active
            // (`mika2680_e_*`, plus bas).
            // Les `check_suite` ROUGES sur `main` sont sorties de cette liste
            // avec mika#2683 : elles ont leur propre classe, et leurs propres
            // tests (`mika2683_a_*`).
            "[GitHub] Check suite success on senara-solutions/mika (branch: fix/2675/x)".into(),
            "[GitHub] New comment on senara-solutions/mika#2675 (t) by @samidarko\nhttps://x\n\nrelance le groom".into(),
            "[GitHub] Issue labeled ready on senara-solutions/mika#2675 — t\nhttps://x\nLabeled by: @samidarko".into(),
            "[GitHub] Issue labeled blocked on senara-solutions/mika#2675 — t\nhttps://x".into(),
            "[GitHub] Issue labeled operator-gated on senara-solutions/mika#2675 — t\nhttps://x".into(),
            "[GitHub] Issue labeled dispatch:ssc on senara-solutions/mika#2675 — t\nhttps://x".into(),
            "[GitHub] Issue labeled needs-build on senara-solutions/mika#2675 — t\nhttps://x".into(),
        ];
        for text in cases {
            let (calls, skipped) = mika2675_run(&text).await;
            assert!(calls >= 1, "le tour doit avoir lieu : {text}");
            assert_eq!(skipped, 0, "aucune ligne d'écart : {text}");
        }
    }

    /// AC2 — un verdict `pass` du relecteur QA sur une PR avec tâche active.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_verdict_pass_qa_tache_active_le_tour_a_lieu() {
        let (state, mock) = mika2675_state();
        mika2675_seed_task(
            &state,
            r#"{"claude_pilot":{"pr_url":"https://github.com/senara-solutions/mika/pull/2680"}}"#,
        )
        .await;
        mika2675_run_on(
            &state,
            "[GitHub] PR review (approved) on senara-solutions/mika#2680 (t) by @mika-platform-qa\nhttps://github.com/senara-solutions/mika/pull/2680#pullrequestreview-1\n\nVERDICT: pass",
        )
        .await;
        assert!(mock.calls_made() >= 1);
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    // ---- mika#2680 vol 3 — classe (e) -------------------------------------
    //
    // Le chemin réel complet, là où les assertions inline de
    // `webhook_prefilter` bouchonnent l'état : ici c'est `LiveState` qui lit
    // `pr_has_active_task` en base. Les deux tests partagent leur texte et ne
    // diffèrent que par la présence de la tâche.

    const MIKA2680_PR_CLOSED: &str = "[GitHub] PR closed: senara-solutions/mika#2680 — fix(x): y (branch: fix/2675/x)\nhttps://github.com/senara-solutions/mika/pull/2680\nMerged: true";

    /// (e) — `merged` sans tâche de boucle : zéro appel LLM, une ligne d'écart.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2680_e_pr_mergee_sans_tache_aucun_appel_llm() {
        let (calls, skipped) = mika2675_run(MIKA2680_PR_CLOSED).await;
        assert_eq!(calls, 0, "aucun tour");
        assert_eq!(skipped, 1, "une ligne d'écart");
    }

    /// Contrôle négatif du précédent : même texte, et la tâche de boucle qui
    /// porte cette PR. Le tour a lieu, aucune ligne d'écart.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2680_e_pr_mergee_avec_tache_le_tour_a_lieu() {
        let (state, mock) = mika2675_state();
        mika2675_seed_task(
            &state,
            r#"{"claude_pilot":{"pr_url":"https://github.com/senara-solutions/mika/pull/2680"}}"#,
        )
        .await;
        mika2675_run_on(&state, MIKA2680_PR_CLOSED).await;
        assert!(mock.calls_made() >= 1);
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    // ---- mika#2675 phase 2 — classe (c) -----------------------------------
    //
    // Sans jeton GitHub (retiré par `mika2675_state`), l'état de la PR est
    // illisible : le quatrième terme (PR fermée) ne peut écarter que via un
    // état bouchonné, exercé sur la porte. Les trois termes textuels, eux,
    // écartent sans forge, donc sur le chemin réel complet.

    const MIKA2675_QA: &str = "mika-platform-qa";

    fn mika2675_review(state: &str, author: &str, body: &str) -> String {
        webhook_prefilter::tests::review(state, author, body)
    }

    /// AC1(c) — chaque terme textuel, sans tâche active : zéro appel LLM.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_c_verdict_non_actionnable_aucun_appel_llm() {
        for (state, author, body) in [
            (
                "commented",
                MIKA2675_QA,
                "VERDICT: hold[review]\n\nÀ trancher.",
            ),
            ("approved", "samidarko", "VERDICT: pass"),
            ("commented", MIKA2675_QA, "VERDICT: peut-être"),
        ] {
            let text = mika2675_review(state, author, body);
            assert_eq!(mika2675_run(&text).await, (0, 1), "{body} / {author}");
        }
    }

    /// AC1(c), terme « sans tâche active » : avec une tâche sur la PR, chaque
    /// verdict non actionnable garde son tour.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_c_tache_active_le_tour_a_lieu() {
        for (author, body) in [
            (MIKA2675_QA, "VERDICT: hold[review]"),
            ("samidarko", "VERDICT: pass"),
            (MIKA2675_QA, "VERDICT: peut-être"),
        ] {
            let (state, mock) = mika2675_state();
            mika2675_seed_task(
                &state,
                r#"{"claude_pilot":{"pr_url":"https://github.com/senara-solutions/mika/pull/2680"}}"#,
            )
            .await;
            mika2675_run_on(&state, &mika2675_review("commented", author, body)).await;
            assert!(mock.calls_made() >= 1, "{body}");
            assert_eq!(mika2675_skipped_rows(&state).await, 0, "{body}");
        }
    }

    /// AC2 et AC3 — verdict actionnable du relecteur sans tâche (état de PR
    /// illisible faute de jeton), revue-consigne sans ligne VERDICT, `hold`
    /// inconnu, `block[*]` d'une autre identité : le tour a lieu.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_c_evenements_legitimes_le_tour_a_lieu() {
        for (state, author, body) in [
            ("approved", MIKA2675_QA, "VERDICT: pass"),
            ("changes_requested", MIKA2675_QA, "VERDICT: block[ac]"),
            ("commented", MIKA2675_QA, "VERDICT: hold[foo]"),
            // L'identité de l'opérateur est partagée : un `block[*]` d'une
            // autre identité n'est notifié à personne, il garde son tour.
            (
                "changes_requested",
                "samidarko",
                "VERDICT: block[security]\n\nFuite de jeton, ne pas merger.",
            ),
            (
                "changes_requested",
                "mika-platform-dev",
                "VERDICT: block[ac]",
            ),
            (
                "commented",
                "samidarko",
                "Renomme cette fonction, puis relance.",
            ),
        ] {
            let (calls, skipped) = mika2675_run(&mika2675_review(state, author, body)).await;
            assert!(calls >= 1, "le tour doit avoir lieu : {body}");
            assert_eq!(skipped, 0, "aucune ligne d'écart : {body}");
        }
    }

    /// AC1(c) quatrième terme, AC3 côté forge — sur la porte, état bouchonné :
    /// PR fermée ou mergée écarte, ouverte ou illisible laisse passer.
    #[tokio::test]
    async fn mika2675_c_etat_de_forge_sur_la_porte() {
        use webhook_prefilter::{Gate, PrForgeState, Release, tests::Stub};
        let (state, _) = mika2675_state();
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let text = mika2675_review("approved", MIKA2675_QA, "VERDICT: pass");
        for (forge, gate) in [
            (Ok(PrForgeState::Merged), Gate::Skipped),
            (Ok(PrForgeState::Closed), Gate::Skipped),
            (Ok(PrForgeState::Open), Gate::Charged(Release::PrOpen)),
            (Err("gh 401"), Gate::Charged(Release::StateUnreadable)),
        ] {
            let stub = Stub {
                pr_task: Some(Ok(false)),
                pr_state: Some(forge),
                ..Stub::default()
            };
            let got =
                webhook_prefilter::skip_turn(&db, &stub, &text, mika2675_touched(false), "r", true)
                    .await;
            assert_eq!(got, gate, "{forge:?}");
        }
        let rows = db
            .get_audit_event_rows_by_tool_name(webhook_prefilter::PREFILTER_SKIPPED_TOOL)
            .await
            .unwrap();
        assert_eq!(rows.len(), 2);
    }

    /// Texte intact après le `verdict_handler` : un handler ultérieur qui le
    /// touche garde le tour ; le `verdict_handler` lui-même, non.
    #[tokio::test]
    async fn mika2675_c_texte_touche_apres_le_verdict_handler() {
        use webhook_prefilter::{Gate, Release};
        let (state, _) = mika2675_state();
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let live = webhook_prefilter::LiveState {
            db: &db,
            github_token: None,
            request_id: "r",
            // Aucun de ces textes n'est de la population de (h) : le champ
            // existe depuis mika#2854, et `None` s'y comporte comme une panne
            // (fail-open), jamais comme une note.
            llm: None,
            // Idem : aucun n'est une fermeture, donc l'instantané d'AC4 n'a
            // pas de sujet.
            closure_snapshot: &webhook_prefilter::ClosureSnapshot::NotAClosure,
        };
        let text = mika2675_review("commented", MIKA2675_QA, "VERDICT: hold[review]");
        let touched = |after| webhook_prefilter::Touched {
            by_any_handler: true,
            after_verdict_handler: after,
            outside_ci_success_handler: true,
            outside_ci_failure_handler: true,
        };
        assert_eq!(
            webhook_prefilter::skip_turn(&db, &live, &text, touched(true), "r", true).await,
            Gate::Charged(Release::TextTouched)
        );
        assert_eq!(
            webhook_prefilter::skip_turn(&db, &live, &text, touched(false), "r", true).await,
            Gate::Skipped
        );
    }

    // ---- mika#2675 phase 3 — classe (b) -----------------------------------
    //
    // `ci_success_handler` ne peut atteindre sa branche DECISION-CORE sans
    // `gh` : les attestations qu'il y écrit sont donc posées en base, sous le
    // `trace_id` que le handler aurait utilisé (le `request_id` du tour). Le
    // reste du chemin est le chemin réel : `run_agent_for_message`, la porte,
    // `LiveState`, la base, et le compteur du LLM bouchonné.

    const MIKA2675_RID: &str = "rid-2675";

    async fn mika2675_seed_hold(state: &AppState, target: &str, after: &str, trace: &str) {
        let db = state.agents.get("mika").unwrap().value().db.clone();
        db.log_audit_event(
            "s",
            ci_success_handler::DECISION_CORE_HOLD_TOOL,
            target,
            None,
            Some(after),
            None,
            Some(trace),
        )
        .await
        .unwrap();
    }

    async fn mika2675_skipped_classes(state: &AppState) -> Vec<Option<String>> {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        agent_state
            .db
            .get_audit_event_rows_by_tool_name(webhook_prefilter::PREFILTER_SKIPPED_TOOL)
            .await
            .unwrap()
            .into_iter()
            .map(|(_, _, after, _)| after)
            .collect()
    }

    /// AC1(b) — une `check_suite` verte sur une tête déjà décidée
    /// DECISION-CORE et notifiée, que cet événement redécide : zéro appel LLM,
    /// une ligne d'audit nommée.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_b_tete_decidee_et_notifiee_aucun_appel_llm() {
        use webhook_prefilter::tests::{GREEN_PR, HEAD_A};
        let (state, mock) = mika2675_state();
        mika2675_seed_hold(&state, HEAD_A, "notified", "rid-avant").await;
        mika2675_seed_hold(&state, HEAD_A, "notified", MIKA2675_RID).await;
        mika2675_run_on(&state, GREEN_PR).await;
        assert_eq!(mock.calls_made(), 0);
        assert_eq!(
            mika2675_skipped_classes(&state).await,
            vec![Some("green_check_suite_head_decided".to_string())]
        );
    }

    /// AC2, AC3 et mutations, de bout en bout : chaque terme rendu faux — et
    /// chaque événement hors population — déclenche le tour LLM.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2675_b_controles_negatifs_le_tour_a_lieu() {
        use webhook_prefilter::tests::{GREEN_PR, HEAD_A};
        let other_sha = "pr:senara-solutions/mika#2678@ffffffffffffffffffffffffffffffffffffffff";
        // (antérieure, cet événement, texte) — None : pas de ligne posée.
        type Case<'a> = (Option<(&'a str, &'a str)>, Option<&'a str>, &'a str);
        let cases: [Case; 6] = [
            // Premier traitement de la tête : aucune décision antérieure.
            (None, Some(HEAD_A), GREEN_PR),
            // Cet événement n'a rien redécidé (dédup 2b/2c, pas de verdict…).
            (Some((HEAD_A, "notified")), None, GREEN_PR),
            // Nouvelle tête : la décision antérieure porte un autre SHA.
            (Some((other_sha, "notified")), Some(HEAD_A), GREEN_PR),
            // Décision antérieure non notifiée.
            (Some((HEAD_A, "not_notified")), Some(HEAD_A), GREEN_PR),
            // `check_suite` en échec ou `timed_out` : jamais candidate.
            (
                Some((HEAD_A, "notified")),
                Some(HEAD_A),
                "[GitHub] Check suite failure on senara-solutions/mika (branch: fix/2675/x)",
            ),
            (
                Some((HEAD_A, "notified")),
                Some(HEAD_A),
                "[GitHub] Check suite timed_out on senara-solutions/mika (branch: fix/2675/x)",
            ),
        ];
        for (prior, mine, text) in cases {
            let (state, mock) = mika2675_state();
            if let Some((target, after)) = prior {
                mika2675_seed_hold(&state, target, after, "rid-avant").await;
            }
            if let Some(target) = mine {
                mika2675_seed_hold(&state, target, "notified", MIKA2675_RID).await;
            }
            mika2675_run_on(&state, text).await;
            assert!(mock.calls_made() >= 1, "{prior:?} / {mine:?} / {text}");
            assert!(
                mika2675_skipped_classes(&state).await.is_empty(),
                "{prior:?} / {mine:?} / {text}"
            );
        }
    }

    /// Sur la porte : texte touché hors `ci_success_handler`, interrupteur
    /// désarmé, audit illisible — le tour a lieu.
    #[tokio::test]
    async fn mika2675_b_porte_texte_interrupteur_et_audit_illisible() {
        use webhook_prefilter::tests::{GREEN_PR, HEAD_A, Stub, hold};
        use webhook_prefilter::{Gate, Release};
        let (state, _) = mika2675_state();
        let db = state.agents.get("mika").unwrap().value().db.clone();
        let decided = || Stub {
            event_rows: Some(Ok(vec![hold(HEAD_A, "notified", "maintenant")])),
            holds: Some(Ok(vec![hold(HEAD_A, "notified", "avant")])),
            ..Stub::default()
        };
        let outside = |o| webhook_prefilter::Touched {
            by_any_handler: true,
            after_verdict_handler: true,
            outside_ci_success_handler: o,
            outside_ci_failure_handler: true,
        };
        for (stub, touched, enabled, gate) in [
            (decided(), outside(false), true, Gate::Skipped),
            (
                decided(),
                outside(true),
                true,
                Gate::Charged(Release::TextTouched),
            ),
            (
                decided(),
                outside(false),
                false,
                Gate::Charged(Release::SwitchDisarmed),
            ),
            (
                Stub {
                    event_rows: Some(Err("db down")),
                    ..Stub::default()
                },
                outside(false),
                true,
                Gate::Charged(Release::StateUnreadable),
            ),
        ] {
            let got =
                webhook_prefilter::skip_turn(&db, &stub, GREEN_PR, touched, "r", enabled).await;
            assert_eq!(got, gate, "{touched:?} / enabled={enabled}");
        }
    }

    // ---- mika#2683 — les sorties « rien à faire » du CI failure handler ---
    //
    // Les textes sont ceux que le gateway a réellement délivrés : la
    // `check_suite` rouge de « Eval Calibration » sur `main` le 2026-10-12 à
    // 17:25Z, et celle de la PR dependabot mika#2682 à 22:12:58Z.

    const MIKA2683_RED_MAIN: &str =
        "[GitHub] Check suite failure on senara-solutions/mika (branch: main)";
    const MIKA2683_TIMED_OUT_MAIN: &str =
        "[GitHub] Check suite timed_out on senara-solutions/mika (branch: main)";

    /// AC(a) — `check_suite` rouge sur `main`, sans tâche active : zéro appel au
    /// modèle, une ligne d'audit de la classe.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2683_a_check_suite_rouge_sur_main_aucun_appel_llm() {
        for text in [MIKA2683_RED_MAIN, MIKA2683_TIMED_OUT_MAIN] {
            let (state, mock) = mika2675_state();
            mika2675_run_on(&state, text).await;
            assert_eq!(mock.calls_made(), 0, "{text}");
            assert_eq!(
                mika2675_skipped_classes(&state).await,
                vec![Some("red_check_suite_default_branch".to_string())],
                "{text}"
            );
        }
    }

    /// AC(a), contrôle négatif du terme d'état : une tâche active sur `main` est
    /// un état que le modèle doit prendre en compte — le tour a lieu.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2683_a_tache_active_sur_main_le_tour_a_lieu() {
        let (state, mock) = mika2675_state();
        mika2675_seed_task(&state, r#"{"claude_pilot":{"branch":"main"}}"#).await;
        mika2675_run_on(&state, MIKA2683_RED_MAIN).await;
        assert!(mock.calls_made() >= 1);
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    // ---- volet (c) : les sorties terminales de l'étape 3 et suivantes ----
    //
    // `try_handle_ci_failure` ne peut atteindre ses étapes 3 à 5 sans `gh` —
    // `mika2675_state` retire le jeton délibérément (voir l'en-tête de cette
    // section). Les lignes que le handler y écrit sont donc POSÉES en base,
    // sous le `trace_id` qu'il aurait utilisé (le `request_id` du tour). Le
    // reste du chemin est le chemin réel : `run_agent_for_message`, la porte,
    // `LiveState`, la base, et le compteur du LLM bouchonné. C'est exactement
    // le montage que la phase 3 a établi pour `mika2675_seed_hold`.
    //
    // Que la notification et la ligne d'audit `surface_for_adoption` soient
    // INCHANGÉES n'est pas réasserté ici : c'est la propriété des tests
    // `mika1745_t*` de `ci_failure_handler.rs`, qui appellent la fonction
    // directement et sont restés intacts dans cette PR. Ce test-ci porte la
    // moitié que ceux-là ne peuvent pas voir : une fois cette ligne écrite,
    // l'événement ne coûte plus de tour.

    /// Le texte réel de la `check_suite` rouge de la PR dependabot mika#2682.
    /// Le suffixe de hachage de la branche groupée est élidé : rien sur le
    /// chemin ne le lit, seul compte « ce n'est pas la branche par défaut ».
    const MIKA2683_RED_PR: &str = "[GitHub] Check suite failure on \
         senara-solutions/mika (branch: dependabot/cargo/cargo-minor-patch)";

    /// Pose une ligne terminale du handler sous le `trace_id` de l'événement.
    async fn mika2683_seed_handler_line(state: &AppState, tool: &str, target: &str, after: &str) {
        let db = state.agents.get("mika").unwrap().value().db.clone();
        db.log_audit_event(
            "s",
            tool,
            target,
            None,
            Some(after),
            None,
            Some(MIKA2675_RID),
        )
        .await
        .unwrap();
    }

    /// AC(c) — branche de PR sans tâche : le handler a signalé pour adoption
    /// (notifié et audité en code), il ne reste rien à décider au modèle.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2683_c_pr_sans_tache_signalee_pour_adoption_aucun_appel_llm() {
        let (state, mock) = mika2675_state();
        mika2683_seed_handler_line(
            &state,
            ci_failure_handler::SURFACE_FOR_ADOPTION_TOOL,
            "pr:senara-solutions/mika#2682@abc123",
            "failure",
        )
        .await;
        mika2675_run_on(&state, MIKA2683_RED_PR).await;
        assert_eq!(mock.calls_made(), 0);
        assert_eq!(
            mika2675_skipped_classes(&state).await,
            vec![Some("ci_failure_surfaced_for_adoption".to_string())]
        );
    }

    /// AC(c) — les deux autres sorties terminales, chacune sous sa classe.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2683_c_les_sorties_terminales_de_letape_3_aucun_appel_llm() {
        for (motive, class) in [
            (
                ci_failure_handler::CI_FAILURE_NO_ACTION_NO_OPEN_PR,
                "ci_failure_no_open_pr",
            ),
            (
                ci_failure_handler::CI_FAILURE_NO_ACTION_TASK_NOT_IN_PROGRESS,
                "ci_failure_task_not_in_progress",
            ),
        ] {
            let (state, mock) = mika2675_state();
            mika2683_seed_handler_line(
                &state,
                ci_failure_handler::CI_FAILURE_NO_ACTION_TOOL,
                "check_suite:senara-solutions/mika@dependabot/cargo/cargo-minor-patch",
                motive,
            )
            .await;
            mika2675_run_on(&state, MIKA2683_RED_PR).await;
            assert_eq!(mock.calls_made(), 0, "{motive}");
            assert_eq!(
                mika2675_skipped_classes(&state).await,
                vec![Some(class.to_string())],
                "{motive}"
            );
        }
    }

    /// AC(c) — branche de PR AVEC tâche `in_progress` : le handler a dispatché
    /// un correctif, c'est un état que le modèle doit prendre en compte. Le
    /// chemin de dispatch est inchangé — le tour a lieu, aucune ligne de skip.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2683_c_pr_avec_tache_in_progress_le_tour_a_lieu() {
        let (state, mock) = mika2675_state();
        mika2675_seed_task(
            &state,
            r#"{"claude_pilot":{"branch":"dependabot/cargo/cargo-minor-patch"}}"#,
        )
        .await;
        mika2683_seed_handler_line(
            &state,
            ci_failure_handler::CI_FAILURE_HANDLED_TOOL,
            "task:1",
            "dispatched",
        )
        .await;
        mika2675_run_on(&state, MIKA2683_RED_PR).await;
        assert!(mock.calls_made() >= 1);
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    /// Contrôle négatif du volet (c) : sans ligne terminale, le tour a lieu.
    /// Sans lui, « la porte lit la trace » serait indistinguable de « la porte
    /// coupe tout ce qui est rouge hors branche par défaut ».
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2683_c_sans_ligne_terminale_le_tour_a_lieu() {
        let (state, mock) = mika2675_state();
        mika2675_run_on(&state, MIKA2683_RED_PR).await;
        assert!(mock.calls_made() >= 1);
        assert_eq!(mika2675_skipped_rows(&state).await, 0);
    }

    // ---- mika#2680 vol 1 — le registre des tours webhook -------------------
    //
    // Les tests unitaires de `webhook_prefilter` épinglent la taxonomie ; ceux
    // d'ici lisent la ligne `webhook_turn_charged` telle qu'un tour RÉEL
    // l'émet, sur le chemin complet `run_agent_for_message`. C'est la seule
    // forme qui peut établir la jointure d'AC1 : le `request_id` du registre
    // et le `trace_id` du `turn_usage` du MÊME tour.
    //
    // La capture est celle de `kg::resolver_tick::tests`, et
    // `install_capturing_subscriber` en est le seul site d'installation permis
    // (mika#2646). Elle se pose par `set_default`, donc par thread, et
    // l'`Interest` d'un callsite est figé par le PREMIER thread qui l'atteint :
    // un voisin non sérialisé qui toucherait `turn_usage` sans abonné
    // l'éteindrait globalement. D'où `#[serial_test::serial]` sur chacun des
    // trois — c'est la moitié porteuse du dispositif, pas une précaution.

    #[derive(Debug, Clone)]
    struct Mika2680Event {
        fields: std::collections::HashMap<String, String>,
    }

    struct Mika2680Layer {
        events: Arc<std::sync::Mutex<Vec<Mika2680Event>>>,
    }

    impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for Mika2680Layer {
        fn on_event(
            &self,
            event: &tracing::Event<'_>,
            _ctx: tracing_subscriber::layer::Context<'_, S>,
        ) {
            let mut fields = std::collections::HashMap::new();
            let mut visitor = Mika2680Visitor(&mut fields);
            event.record(&mut visitor);
            if let Ok(mut events) = self.events.lock() {
                events.push(Mika2680Event { fields });
            }
        }
    }

    struct Mika2680Visitor<'a>(&'a mut std::collections::HashMap<String, String>);

    impl tracing::field::Visit for Mika2680Visitor<'_> {
        fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
            self.0
                .insert(field.name().to_string(), format!("{value:?}"));
        }
        fn record_str(&mut self, field: &tracing::field::Field, value: &str) {
            self.0.insert(field.name().to_string(), value.to_string());
        }
        fn record_bool(&mut self, field: &tracing::field::Field, value: bool) {
            self.0.insert(field.name().to_string(), value.to_string());
        }
    }

    fn mika2680_capture() -> (
        tracing::subscriber::DefaultGuard,
        Arc<std::sync::Mutex<Vec<Mika2680Event>>>,
    ) {
        use tracing_subscriber::layer::SubscriberExt;
        let events = Arc::new(std::sync::Mutex::new(Vec::new()));
        let subscriber = tracing_subscriber::registry().with(Mika2680Layer {
            events: Arc::clone(&events),
        });
        let guard = crate::test_utils::test_helpers::install_capturing_subscriber(subscriber);
        (guard, events)
    }

    /// Joue un tour webhook **avant** toute installation d'abonné, pour
    /// enregistrer les callsites que la capture doit lire.
    ///
    /// `#[serial]` sur toute la famille ferme la course entre voisins, mais
    /// pas celle-ci : un callsite ne s'enregistre qu'à sa PREMIÈRE atteinte
    /// dans le processus, et son `Interest` est alors décidé par le dispatcher
    /// du thread qui l'enregistre. `turn_usage` est atteint par n'importe quel
    /// tour d'agent du crate, bien au-delà de cette famille — l'annoter
    /// partout n'est pas une frontière qu'on puisse tenir.
    ///
    /// L'ordre « tour à blanc, PUIS capture » la rend sans objet :
    /// l'enregistrement a lieu sans abonné, donc éteint, et le
    /// `rebuild_interest_cache()` qu'`install_capturing_subscriber` appelle
    /// juste après le rallume sous le nôtre — le rebuild réévalue les
    /// callsites DÉJÀ enregistrés, et ne peut rien pour ceux qui le seront
    /// après. La capture ne dépend donc plus de qui arrive premier.
    ///
    /// État distinct à chaque fois : ce tour-là compte un appel LLM et écrit
    /// ses lignes d'audit, qu'aucune assertion ne doit voir.
    async fn mika2680_warm_callsites() {
        let (state, _) = mika2675_state();
        mika2675_run_on(&state, MIKA2680_COMMENT).await;
    }

    fn mika2680_events_named(
        events: &Arc<std::sync::Mutex<Vec<Mika2680Event>>>,
        name: &str,
    ) -> Vec<Mika2680Event> {
        events
            .lock()
            .unwrap()
            .iter()
            .filter(|e| e.fields.get("event").map(String::as_str) == Some(name))
            .cloned()
            .collect()
    }

    /// Pose `MIKA_WEBHOOK_PREFILTER` le temps d'un test et le restaure — par
    /// `Drop`, donc y compris sur panique : une restauration écrite en fin de
    /// corps laisserait la variable posée pour toute la suite dès le premier
    /// échec. Elle est process-globale, et `#[serial_test::serial]` est ce qui
    /// empêche un voisin de la lire pendant qu'elle l'est.
    struct Mika2680EnvGuard(Option<String>);

    impl Mika2680EnvGuard {
        fn set(value: &str) -> Self {
            let previous = std::env::var(webhook_prefilter::PREFILTER_ENV).ok();
            unsafe { std::env::set_var(webhook_prefilter::PREFILTER_ENV, value) };
            Self(previous)
        }
    }

    impl Drop for Mika2680EnvGuard {
        fn drop(&mut self) {
            match self.0.take() {
                Some(previous) => unsafe {
                    std::env::set_var(webhook_prefilter::PREFILTER_ENV, previous)
                },
                None => unsafe { std::env::remove_var(webhook_prefilter::PREFILTER_ENV) },
            }
        }
    }

    /// Un commentaire d'opérateur sur un ticket sans tâche de boucle : la
    /// classe (h) de la mesure 2, 79 % de la fenêtre du 2026-10-08. Le tour a
    /// bien lieu, ce qui en fait le porteur naturel d'AC1.
    ///
    /// **Depuis mika#2854 ce texte est DANS la population du pré-filtre** :
    /// (h) le classe `human_text_no_task`, et l'interrupteur de triage étant
    /// livré désarmé, la relâche est `triage_disarmed` et le tour est gardé.
    /// Donc `candidate` est désormais PRÉSENT ici. La moitié d'AC6 qui demande
    /// un champ ABSENT a déménagé sur [`MIKA2854_COMMENT_SANS_URL`] — le même
    /// gabarit à la ligne d'URL près, seul écart qui sorte de la population.
    /// Le fixture n'a pas bougé d'un octet : ce qui a changé est ce que le
    /// dépôt sait en faire, et le test doit le dire plutôt que de choisir un
    /// texte qui l'épargne.
    const MIKA2680_COMMENT: &str = "[GitHub] New comment on senara-solutions/mika#2680 (t) by @samidarko\nhttps://github.com/senara-solutions/mika/issues/2680\n\nrelance le groom";

    /// Le même gabarit que [`MIKA2680_COMMENT`], sans sa ligne d'URL : (h) n'a
    /// alors aucune clé à donner à `has_active_self_dev_task_for_issue`, donc
    /// ne peut pas savoir si le ticket porte une tâche de boucle — et AC7
    /// interdit de deviner. Hors population, `candidate` MANQUE.
    const MIKA2854_COMMENT_SANS_URL: &str =
        "[GitHub] New comment on senara-solutions/mika#2680 (t) by @samidarko\n\nrelance le groom";

    /// AC1 — un tour webhook qui a lieu émet UNE ligne de registre, et son
    /// `request_id` est le `trace_id` du `turn_usage` du même tour.
    ///
    /// C'est toute la jointure de l'instrument : sans elle, le registre dirait
    /// « un tour a eu lieu » sans qu'on puisse lui attacher son coût, et le
    /// chiffrage de vol 2 n'aurait aucun moyen de rapprocher les deux tables.
    /// La non-vacuité est assertée aussi — deux champs vides sont égaux.
    ///
    /// AC6 s'y lit en passant, dans sa moitié PRÉSENTE depuis mika#2854 : le
    /// texte est dans la population de (h), relâché `triage_disarmed`. La
    /// moitié absente est sur
    /// [`mika2854_hors_population_le_candidat_manque_toujours`].
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2680_le_registre_se_joint_au_cout_du_tour() {
        mika2680_warm_callsites().await;
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2675_state();
        mika2675_run_on(&state, MIKA2680_COMMENT).await;

        assert!(mock.calls_made() >= 1, "le tour doit avoir lieu");
        assert_eq!(mika2675_skipped_rows(&state).await, 0);

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1, "une ligne de registre, et une seule");
        let usage = mika2680_events_named(&events, "turn_usage");
        assert!(!usage.is_empty(), "le tour facturé doit avoir un coût");

        let request_id = charged[0].fields.get("request_id").expect("request_id");
        let trace_id = usage[0].fields.get("trace_id").expect("trace_id");
        assert!(
            !request_id.is_empty(),
            "une jointure sur du vide n'en est pas une"
        );
        assert_eq!(
            request_id, trace_id,
            "AC1 — la jointure du registre au coût"
        );

        assert_eq!(
            charged[0].fields.get("trigger").map(String::as_str),
            Some("issue_comment")
        );
        assert_eq!(
            charged[0].fields.get("text_touched").map(String::as_str),
            Some("false")
        );
        assert_eq!(
            charged[0]
                .fields
                .get("prefilter_enabled")
                .map(String::as_str),
            Some("true"),
            "interrupteur armé par défaut"
        );
        assert_eq!(
            charged[0].fields.get("candidate").map(String::as_str),
            Some("human_text_no_task"),
            "mika#2854 — (h) classe ce texte, et le tour est gardé quand même"
        );
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("triage_disarmed"),
            "mika#2854 — l'interrupteur de (h) est livré désarmé"
        );
    }

    /// AC6, moitié ABSENTE — le contrôle négatif de la précédente.
    ///
    /// Sans les deux, « le champ est absent » et « le champ est toujours
    /// absent » rendent les mêmes octets : un `emit_turn_charged` qui aurait
    /// perdu son bras `Some` passerait la paire à moitié. Le texte est le même
    /// gabarit qu'AC1 à la ligne d'URL près, pour que l'écart mesuré soit
    /// l'extractibilité de l'URL et rien d'autre.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_hors_population_le_candidat_manque_toujours() {
        mika2680_warm_callsites().await;
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2675_state();
        mika2675_run_on(&state, MIKA2854_COMMENT_SANS_URL).await;

        assert!(mock.calls_made() >= 1, "le tour doit avoir lieu");
        assert_eq!(mika2675_skipped_rows(&state).await, 0);

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1, "une ligne de registre, et une seule");
        assert_eq!(
            charged[0].fields.get("trigger").map(String::as_str),
            Some("issue_comment"),
            "contrôle positif : le tour a bien un déclencheur nommé"
        );
        assert!(
            !charged[0].fields.contains_key("candidate"),
            "AC6 — hors population, le champ MANQUE (motif mika#2331)"
        );
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("not_classified")
        );
    }

    /// AC4 — un tour écarté n'émet AUCUNE ligne de registre.
    ///
    /// Le registre compte les tours **payés** ; une ligne sur un tour écarté
    /// ferait compter deux fois ce que `webhook_prefilter_skipped` compte déjà,
    /// et sur une population disjointe de celle qu'il nomme.
    ///
    /// La ligne d'audit est assertée d'abord : sans elle, « aucune ligne de
    /// registre » voudrait aussi bien dire « le tour n'a jamais été écarté »
    /// que « le tour a été écarté et s'est tu » (classe mika#2205).
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2680_un_tour_ecarte_nemet_aucune_ligne_de_registre() {
        mika2680_warm_callsites().await;
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2675_state();
        mika2675_run_on(&state, MIKA2675_GREEN_MAIN).await;

        assert_eq!(mock.calls_made(), 0, "la classe (a) écarte ce tour");
        assert_eq!(
            mika2675_skipped_rows(&state).await,
            1,
            "contrôle positif : l'écart a bien eu lieu"
        );

        assert!(
            mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT)
                .is_empty(),
            "AC4 — un tour écarté n'est pas un tour facturé"
        );
        assert!(
            mika2680_events_named(&events, "turn_usage").is_empty(),
            "et il n'a coûté aucun appel"
        );
    }

    /// AC5 — interrupteur désarmé : le tour a lieu, le registre le dit, et il
    /// dit aussi que l'interrupteur l'était.
    ///
    /// C'est la fenêtre qu'on veut précisément pouvoir mesurer : le même texte
    /// qu'AC4 écarte traverse ici, et la ligne porte `prefilter_enabled=false`
    /// — sans quoi un chiffrage lirait une flambée de tours sans pouvoir dire
    /// qu'elle vient du désarmement plutôt que du trafic.
    ///
    /// `candidate` est PRÉSENT : l'événement est dans la population du
    /// pré-filtre et a gardé son tour. C'est l'autre moitié d'AC6 — celle
    /// qu'un champ toujours absent rendrait indistinguable.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2680_linterrupteur_desarme_le_registre_le_dit() {
        mika2680_warm_callsites().await;
        let _env = Mika2680EnvGuard::set("0");
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2675_state();
        mika2675_run_on(&state, MIKA2675_GREEN_MAIN).await;

        assert!(mock.calls_made() >= 1, "désarmé, rien n'est filtré");
        assert_eq!(mika2675_skipped_rows(&state).await, 0);

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1);
        assert_eq!(
            charged[0]
                .fields
                .get("prefilter_enabled")
                .map(String::as_str),
            Some("false"),
            "AC5 — la ligne nomme l'état de l'interrupteur"
        );
        assert_eq!(
            charged[0].fields.get("trigger").map(String::as_str),
            Some("check_suite_default_branch")
        );
        assert_eq!(
            charged[0].fields.get("candidate").map(String::as_str),
            Some("green_default_branch"),
            "dans la population, et le tour a quand même eu lieu"
        );
    }

    /// Le `trigger` se lit sur le texte d'AVANT les handlers — **au site
    /// d'appel**, et pas seulement dans `trigger_class`.
    ///
    /// La classe (f) du ticket : une revue sans ligne `VERDICT:` lisible, que
    /// le `verdict_handler` remplace par son pré-digest. Ce pré-digest ouvre
    /// sur sa propre balise, et `trigger_class` ne lit QUE la première ligne :
    /// calculé sur `req.text`, le `trigger` dirait `other` — le terme de repli
    /// qu'AC3 réserve à l'attrape-tout du gateway. Le chiffrage de vol 2
    /// verserait dans `other` une population `pr_review` entière, et c'est la
    /// seule assertion de la branche qui bouge : la mutation a été jouée, les
    /// dix autres tests mika#2680 sont restés verts.
    ///
    /// Les tests unitaires de `webhook_prefilter` épinglent la fonction pure ;
    /// aucun d'eux ne peut voir QUEL texte le site d'appel lui passe.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2680_le_site_dappel_classe_le_texte_davant_les_handlers() {
        mika2680_warm_callsites().await;
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2675_state();
        let text = mika2675_review(
            "commented",
            "samidarko",
            "Renomme cette fonction, puis relance.",
        );
        mika2675_run_on(&state, &text).await;

        assert!(mock.calls_made() >= 1, "le tour doit avoir lieu");
        assert_eq!(mika2675_skipped_rows(&state).await, 0);

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1, "une ligne de registre, et une seule");
        assert_eq!(
            charged[0].fields.get("text_touched").map(String::as_str),
            Some("true"),
            "contrôle positif : sans réécriture, l'assertion suivante ne prouve rien"
        );
        assert_eq!(
            charged[0].fields.get("trigger").map(String::as_str),
            Some("pr_review"),
            "le registre classe l'original, jamais le pré-digest du handler"
        );

        // Garde de non-vacuité : la mutation n'est observable que parce que la
        // forme substituée ouvre sur la balise du handler. Si le pré-digest
        // reprenait un jour la première ligne de l'original, ce test passerait
        // des deux côtés de la mutation — et se tairait là-dessus.
        assert_eq!(
            webhook_prefilter::trigger_class("<verdict_handler>\nautre chose").as_str(),
            "other",
            "la forme que le handler substitue ne classe pas en pr_review"
        );
    }

    // ---- mika#2855 vol d'instrument — le second terme du registre ----------
    //
    // Les tests unitaires de `webhook_turn_outcome` épinglent la lecture du
    // marqueur ; celui d'ici lit la ligne telle qu'un tour RÉEL l'émet, sur le
    // chemin complet `run_agent_for_message`. C'est la seule forme qui peut
    // établir que le texte que le moteur a produit atteint le parseur : un
    // appel direct à `parse_attestation` serait vert même si le site d'émission
    // passait `None`.
    //
    // Aucun nouveau harnais : la capture, le réchauffage des callsites et le
    // `#[serial]` sont ceux de mika#2680 juste au-dessus, pour la raison qui
    // les a fait naître (l'`Interest` d'un callsite est figé par le premier
    // thread qui l'atteint).

    /// Un état dont le modèle rend `final_text` à chaque appel.
    ///
    /// L'attestation est un fait du **texte du modèle**, et `mika2675_state`
    /// câble un mock qui dit « Noted. » — donc qui n'atteste rien. Un test bâti
    /// sur lui n'aurait pu asserter que le repli `outcome_absent`, lequel est
    /// aussi ce que rend un parseur cassé de bout en bout.
    fn mika2855_state_repondant(final_text: &str) -> AppState {
        use mika_common::llm::mock::{MockLlmProvider, text_response};
        let (state, _) = mika2675_state();
        let mock = Arc::new(
            MockLlmProvider::builder()
                .responses((0..8).map(|_| text_response(final_text)).collect())
                .build(),
        );
        {
            let mut entry = state.agents.get_mut("mika").unwrap();
            Arc::get_mut(entry.value_mut())
                .expect("AgentState détenu par la seule table")
                .llm = mock;
        }
        state
    }

    /// AC1 — un tour webhook qui a lieu émet la ligne d'ISSUE, elle porte ses
    /// trois champs, et son `request_id` est celui de la ligne d'ENTRÉE du même
    /// tour.
    ///
    /// La jointure par `request_id` est tout le dispositif : la ligne d'entrée
    /// porte le coût et la `release`, celle de sortie porte l'issue, et c'est
    /// leur rapprochement qui permet de chiffrer les arrêts par numéro. Deux
    /// moitiés qu'on ne peut pas joindre ne mesurent rien.
    ///
    /// `agent_id` est asserté parce que
    /// `scripts/measure-webhook-turn-cost:204` filtre **chaque** ligne du
    /// corpus sur `--agent` : une ligne de sortie sans ce champ est écartée par
    /// le lecteur, donc muette, sans que rien ne le dise.
    ///
    /// `outcome` est asserté sur une valeur ATTESTÉE, et non sur le repli :
    /// `outcome_absent` est aussi ce que rendrait un site d'émission qui ne
    /// passerait jamais le texte du tour. La valeur nommée est le contrôle de
    /// non-vacuité du chemin complet.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2855_la_ligne_dissue_se_joint_a_la_ligne_dentree() {
        mika2680_warm_callsites().await;
        let (_guard, events) = mika2680_capture();
        let state = mika2855_state_repondant("Dispatched the review.\n\nWebhook-Outcome: review");
        mika2675_run_on(&state, MIKA2680_COMMENT).await;

        assert_eq!(
            mika2675_skipped_rows(&state).await,
            0,
            "le tour a bien lieu"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1, "contrôle positif : la ligne d'entrée");
        let outcome = mika2680_events_named(
            &events,
            super::webhook_turn_outcome::WEBHOOK_TURN_OUTCOME_EVENT,
        );
        assert_eq!(outcome.len(), 1, "une ligne d'issue, et une seule");

        let request_id = outcome[0].fields.get("request_id").expect("request_id");
        assert!(
            !request_id.is_empty(),
            "une jointure sur du vide n'en est pas une"
        );
        assert_eq!(
            Some(request_id),
            charged[0].fields.get("request_id"),
            "AC1 — les deux moitiés du registre portent le même tour"
        );
        assert_eq!(
            outcome[0].fields.get("agent_id").map(String::as_str),
            Some("mika"),
            "le lecteur filtre chaque ligne sur l'agent"
        );
        assert_eq!(
            outcome[0].fields.get("outcome").map(String::as_str),
            Some("review"),
            "AC1 — l'issue attestée par le modèle traverse jusqu'à la ligne"
        );
    }

    // ---------------------------------------------------------------------
    // mika#2854 — la classe (h) de bout en bout
    //
    // Les tests unitaires de `webhook_prefilter` et de `comment_triage`
    // épinglent le décideur et la grammaire sur des bouchons. Aucun d'eux ne
    // peut voir ce que la classe fait d'un VRAI tour : que le triage est le
    // premier appel LLM du tour et le seul quand la note gagne, que la note
    // atteint la base de l'agent, qu'elle y est retrouvable, et que l'audit et
    // le registre disent la même branche. C'est ce que ces tests mesurent, par
    // le même harnais que mika#2675/#2680 — donc par `run_agent_for_message`,
    // avec le `LiveState` de production et son `llm: Some(…)`.
    // ---------------------------------------------------------------------

    const MIKA2854_ISSUE_URL: &str = "https://github.com/senara-solutions/mika/issues/2854";

    /// Un commentaire d'opérateur sur un ticket sans tâche de boucle, avec le
    /// fragment `#issuecomment-…` que porte un vrai webhook : c'est lui que
    /// C1 tronque à l'extraction, et sans cette troncature la clé d'état
    /// n'aurait aucune chance de correspondre.
    const MIKA2854_COMMENT: &str = "[GitHub] New comment on senara-solutions/mika#2854 (t) by @samidarko\nhttps://github.com/senara-solutions/mika/issues/2854#issuecomment-123\n\nlève operator-gated sur #2784, je valide le vol";

    /// L'autre moitié de (h) — AC4, livrée par ce vol : la fermeture du même
    /// ticket, **URL en ligne 2 comprise**.
    ///
    /// Cette URL est ce qui la fait entrer en population : une fermeture sans
    /// elle reste hors population (§ D15 du plan), pour la même raison que la
    /// moitié commentaire — aucune clé d'état n'en est extractible.
    const MIKA2854_ISSUE_CLOSED: &str = "[GitHub] Issue closed: senara-solutions/mika#2854 — t\nhttps://github.com/senara-solutions/mika/issues/2854";

    /// Le même état que [`mika2675_state`], dont la séquence de réponses est
    /// reprogrammée : la **première** est le verdict du triage, les suivantes
    /// servent le tour complet s'il a lieu.
    ///
    /// L'ordre est le contrat : le triage est consulté avant le tour, donc son
    /// verdict est la réponse n° 1. Un test qui compte `calls_made()` mesure
    /// exactement ça — `1` veut dire « le triage a parlé et le tour ne s'est
    /// pas ouvert ».
    fn mika2854_state(verdict: &str) -> (AppState, Arc<mika_common::llm::mock::MockLlmProvider>) {
        use mika_common::llm::mock::text_response;
        let (state, mock) = mika2675_state();
        let mut responses = vec![text_response(verdict)];
        responses.extend((0..8).map(|_| text_response("Noted.")));
        mock.clear_and_set(responses);
        (state, mock)
    }

    /// Une tâche de boucle vivante sur un ticket.
    ///
    /// La clé est `reference_url`, **pas** les métadonnées : c'est ce que lit
    /// `find_active_self_dev_task_for_issue`, et une tâche semée par
    /// [`mika2675_seed_task`] (qui laisse `reference_url` à `None`) serait
    /// invisible à AC7 — le test passerait alors pour la mauvaise raison.
    async fn mika2854_seed_issue_task(state: &AppState, issue_url: &str) {
        let db = state.agents.get("mika").unwrap().value().db.clone();
        db.create_task(crate::db::NewTask {
            agent_id: db.agent_id.clone(),
            team_run_id: None,
            parent_task_id: None,
            depth: 0,
            label: "self-dev".to_string(),
            trigger_type: "manual".to_string(),
            cron_expr: None,
            event_source: None,
            event_offset_secs: None,
            condition_expr: None,
            next_fire_at: None,
            timeout_at: None,
            action_type: "none".to_string(),
            action_config: "{}".to_string(),
            input_context: None,
            created_by_session: None,
            created_trace_id: None,
            reference_url: Some(issue_url.to_string()),
            source: Some("self_dev".to_string()),
            metadata: None,
            r#type: None,
            dispatch_class: None,
        })
        .await
        .unwrap();
    }

    /// Les lignes d'écart du tour, **nommées** — par `trace_id` plutôt que par
    /// `tool_name`, parce que le premier rend des champs nommés là où le second
    /// rend un quadruplet positionnel dont une permutation passerait au vert.
    async fn mika2854_skipped_rows(state: &AppState) -> Vec<crate::db::AuditEvent> {
        let agent_state = state.agents.get("mika").unwrap().value().clone();
        agent_state
            .db
            .get_audit_events_by_trace_ids(vec!["rid-2675".to_string()])
            .await
            .unwrap()
            .into_iter()
            .filter(|l| l.tool_name == webhook_prefilter::PREFILTER_SKIPPED_TOOL)
            .collect()
    }

    /// V1 — une note écarte le tour de bout en bout, et laisse ses deux traces.
    ///
    /// L'économie se lit sur `calls_made()` : **un** appel, celui du triage.
    /// C'est le chiffre que le vol 2 comparera aux 13 tours / 1 007 748 tokens
    /// de la mesure 3 — un test qui n'assertait que la ligne d'audit laisserait
    /// « le tour a été écarté » et « le tour a été écarté après l'avoir payé »
    /// rendre les mêmes octets.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v1_une_note_ecarte_le_tour_de_bout_en_bout() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("NOTE: accusé de réception, rien à décider");
        mika2675_run_on(&state, MIKA2854_COMMENT).await;

        assert_eq!(
            mock.calls_made(),
            1,
            "V1 — le triage seul est payé, le tour complet ne s'ouvre pas"
        );

        let ecartees = mika2854_skipped_rows(&state).await;
        assert_eq!(ecartees.len(), 1, "une ligne d'audit, et une seule");
        assert_eq!(
            ecartees[0].after_value.as_deref(),
            Some(webhook_prefilter::PrefilterClass::CommentTriagedNote.as_str()),
            "AC5 — la ligne porte la classe (h) et la branche prise"
        );
        assert_eq!(
            ecartees[0].target_key,
            format!("issue_comment:{MIKA2854_ISSUE_URL}"),
            "la clé ne porte pas le fragment #issuecomment-… (C1)"
        );

        // AC4 du registre de mika#2680 : un tour écarté n'est pas facturé.
        assert!(
            mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT)
                .is_empty(),
            "un tour écarté par (h) n'émet aucune ligne de registre"
        );

        let db = state.agents.get("mika").unwrap().value().db.clone();
        let notes = db.search_events("Triage webhook").await.unwrap();
        assert_eq!(notes.len(), 1, "une note en mémoire, et une seule");
        assert!(
            notes[0].description.contains(MIKA2854_ISSUE_URL),
            "la note nomme son ticket : {:?}",
            notes[0].description
        );
        assert_eq!(
            notes[0].context.as_deref(),
            Some("accusé de réception, rien à décider"),
            "le texte du verdict vit dans le contexte, pas dans la clé"
        );

        // V9, seconde moitié : une note qu'on ne retrouve pas est une note qui
        // n'a pas été prise. L'indexation est ce qui la rend visible à
        // `search_memory`, et rien dans l'écriture ne la garantit.
        let trouvees = db.fts_search("Triage", 10, Some("event")).await.unwrap();
        assert!(
            !trouvees.is_empty(),
            "V9 — la note doit être indexée, donc retrouvable"
        );
    }

    /// V2 — une décision escalade vers le tour complet d'aujourd'hui, et le
    /// registre nomme la branche prise.
    ///
    /// C'est le contrôle négatif central du ticket joué de bout en bout : le
    /// texte porte un ordre d'opérateur, et rien ne l'a dégradé en note. Les
    /// deux assertions sont solidaires — `calls_made() >= 2` dit que le tour a
    /// eu lieu, zéro ligne d'audit dit qu'il n'a pas été écarté *aussi*.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v2_une_decision_escalade_vers_le_tour_complet() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("DECISION");
        mika2675_run_on(&state, MIKA2854_COMMENT).await;

        assert!(
            mock.calls_made() >= 2,
            "V2 — le triage, puis le tour complet (vu : {})",
            mock.calls_made()
        );
        assert!(
            mika2854_skipped_rows(&state).await.is_empty(),
            "aucun écart : l'ordre n'a pas été dégradé"
        );

        let db = state.agents.get("mika").unwrap().value().db.clone();
        assert!(
            db.search_events("Triage webhook").await.unwrap().is_empty(),
            "l'invariant central — aucune note sur un ordre d'opérateur"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1, "une ligne de registre, et une seule");
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("triage_escalated"),
            "AC5 — le registre nomme la branche, pas seulement le tour"
        );
        assert_eq!(
            charged[0].fields.get("candidate").map(String::as_str),
            Some("human_text_no_task")
        );
    }

    /// AC3 de bout en bout — un verdict illisible rend le tour complet.
    ///
    /// Le mock de [`mika2675_state`] répond `"Noted."` : ni `DECISION`, ni
    /// `NOTE:`. C'est la panne la plus probable en production (un modèle qui
    /// préface), et c'est elle qui doit fail-open. Sans ce test, le fail-open
    /// n'est épinglé que sur des bouchons qui court-circuitent la grammaire.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_un_verdict_illisible_rend_le_tour_complet() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("Voici mon analyse : c'est une note.");
        mika2675_run_on(&state, MIKA2854_COMMENT).await;

        assert!(
            mock.calls_made() >= 2,
            "AC3 — illisible vaut tour complet (vu : {})",
            mock.calls_made()
        );
        assert!(mika2854_skipped_rows(&state).await.is_empty());

        let db = state.agents.get("mika").unwrap().value().db.clone();
        assert!(
            db.search_events("Triage webhook").await.unwrap().is_empty(),
            "AC3 — jamais la note"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1);
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("triage_unreadable"),
            "la relâche distingue l'illisible de l'escalade — deux populations \
             sous un même nom ne se soustraient pas (mika#2205)"
        );
    }

    /// V7 — AC4 de bout en bout : une fermeture sur un ticket **sans** tâche de
    /// boucle est triée comme un commentaire, et la note écarte le tour.
    ///
    /// `calls_made() == 1` est l'économie : le triage a parlé et le tour complet
    /// ne s'est pas ouvert. C'est ce test qui remplace le contrôle de vol 1
    /// (« une fermeture garde son tour, la moitié n'est pas livrée en douce ») —
    /// la livraison l'a périmé, et le laisser vert aurait voulu dire qu'AC4
    /// n'était pas câblée.
    ///
    /// La cible est `issue_closed:<url>` : c'est la seconde moitié de V2, lue
    /// là où le vol la produit vraiment. Sans elle, les deux moitiés de (h)
    /// seraient indiscernables dans le registre (mika#2205).
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v7_une_fermeture_sans_tache_est_triee_de_bout_en_bout() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("NOTE: ticket livré, rien à décider");
        mika2675_run_on(&state, MIKA2854_ISSUE_CLOSED).await;

        assert_eq!(
            mock.calls_made(),
            1,
            "V7 — le triage seul est payé, le tour complet ne s'ouvre pas"
        );

        let ecartees = mika2854_skipped_rows(&state).await;
        assert_eq!(ecartees.len(), 1, "une ligne d'audit, et une seule");
        assert_eq!(
            ecartees[0].after_value.as_deref(),
            Some(webhook_prefilter::PrefilterClass::CommentTriagedNote.as_str()),
            "AC5 — la ligne porte la classe (h) et la branche prise"
        );
        assert_eq!(
            ecartees[0].target_key,
            format!("issue_closed:{MIKA2854_ISSUE_URL}"),
            "V2 — la cible nomme la moitié FERMETURE, pas `issue_comment`"
        );

        // L'audit et le registre disent la même branche : écartée ici, donc
        // aucune ligne de facturation. Les deux ensemble séparent « écarté »
        // de « écarté après avoir payé ».
        assert!(
            mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT)
                .is_empty(),
            "un tour écarté par (h) n'émet aucune ligne de registre"
        );

        let db = state.agents.get("mika").unwrap().value().db.clone();
        let notes = db.search_events("Triage webhook").await.unwrap();
        assert_eq!(notes.len(), 1, "une note en mémoire, et une seule");
        assert!(
            notes[0].description.contains(MIKA2854_ISSUE_URL),
            "la note nomme son ticket : {:?}",
            notes[0].description
        );
        assert_eq!(
            notes[0].context.as_deref(),
            Some("ticket livré, rien à décider"),
            "le texte du verdict vit dans le contexte, pas dans la clé"
        );
    }

    /// V6 — **AC7 avant le nettoyage** : une fermeture sur un ticket qui porte
    /// une tâche de boucle vivante garde le tour complet.
    ///
    /// C'est le test du point dur du ticket, et le seul qui puisse le voir.
    /// `upstream_close_handler::try_handle_upstream_close` tourne **avant** la
    /// porte et marque terminales les lignes de suivi du ticket qu'on ferme ;
    /// une garde AC7 qui lirait l'état depuis la porte lirait donc l'état
    /// d'**après** ce nettoyage — `false` — et trierait un ticket qui a une
    /// tâche vivante. L'instantané est pris bien plus tôt, juste après
    /// `original_github_text`, et c'est ce que ces quatre assertions mesurent.
    ///
    /// Il rougit si quelqu'un déplace la capture après le handler, et il rougit
    /// aussi si on l'approche « juste avant » lui : un handler inséré entre les
    /// deux rouvrirait la classe en silence.
    ///
    /// Le bouchon est le contrôle de non-vacuité : il noterait tout si on
    /// l'interrogeait, donc un tour complet ici ne peut pas venir d'un verdict
    /// d'escalade. Et la tâche est semée par `reference_url` — c'est la clé que
    /// lit `find_active_self_dev_task_for_issue`, et une tâche semée sans elle
    /// laisserait le test vert pour la mauvaise raison.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v6_ac7_la_fermeture_lit_letat_davant_le_nettoyage() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("NOTE: ticket livré, rien à décider");
        mika2854_seed_issue_task(&state, MIKA2854_ISSUE_URL).await;
        mika2675_run_on(&state, MIKA2854_ISSUE_CLOSED).await;

        assert!(mock.calls_made() >= 1, "AC7 — le tour d'aujourd'hui a lieu");
        assert!(
            mika2854_skipped_rows(&state).await.is_empty(),
            "AC7 — aucun écart : le ticket a une tâche vivante"
        );

        let db = state.agents.get("mika").unwrap().value().db.clone();
        assert!(
            db.search_events("Triage webhook").await.unwrap().is_empty(),
            "AC7 — aucune note : le triage n'a pas été consulté"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1);
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("issue_task_active"),
            "la relâche dit AC7, et non le désarmement, l'escalade ou \
             l'instantané absent — c'est ce qui rougit si la capture a glissé \
             après `upstream_close_handler`"
        );
    }

    /// V8, moitié e2e — désarmée, la fermeture ne lit rien et garde son tour.
    ///
    /// La moitié unité (`webhook_prefilter`) assère que l'instantané rend
    /// `Disarmed`, donc qu'aucune lecture de base n'a lieu. Celle-ci assère ce
    /// que le tour en fait : `triage_disarmed`, pas `closure_snapshot_absent`.
    /// Les deux termes sont distincts exprès — un désarmement et un câblage
    /// cassé rendent tous deux le tour complet, et seul le nom les sépare.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v8_desarmee_la_fermeture_ne_lit_rien() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(false);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("NOTE: ticket livré, rien à décider");
        mika2675_run_on(&state, MIKA2854_ISSUE_CLOSED).await;

        assert!(mock.calls_made() >= 1, "le tour complet a lieu");
        assert!(mika2854_skipped_rows(&state).await.is_empty());

        let db = state.agents.get("mika").unwrap().value().db.clone();
        assert!(
            db.search_events("Triage webhook").await.unwrap().is_empty(),
            "V8 — désarmée, la classe n'écrit aucune note"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1);
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("triage_disarmed"),
            "le désarmement porte son propre nom, jamais celui de l'instantané \
             absent"
        );
    }

    /// V9 — la re-livraison d'un même webhook ne laisse qu'une note, et deux
    /// lignes d'audit.
    ///
    /// Les deux chiffres sont le contrat, et ils divergent exprès : la ligne
    /// d'audit est le registre des décisions du triage (une par événement, donc
    /// chiffrable), la note est une courtoisie de lecture (une par ticket et par
    /// jour, parce qu'un verdict de LLM n'est pas déterministe et qu'une
    /// seconde ligne ne dirait rien de neuf). Asserter le même chiffre des deux
    /// côtés serait choisir l'un des deux rôles au hasard.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v9_une_relivraison_ne_double_pas_la_note() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (state, mock) = mika2854_state("NOTE: accusé de réception");
        // La seconde livraison consomme la réponse n° 2 : elle doit être un
        // `NOTE:` aussi, sinon ce test mesurerait un changement de verdict.
        mock.clear_and_set(vec![
            mika_common::llm::mock::text_response("NOTE: accusé de réception"),
            mika_common::llm::mock::text_response("NOTE: accusé, deuxième passage"),
        ]);

        mika2675_run_on(&state, MIKA2854_COMMENT).await;
        mika2675_run_on(&state, MIKA2854_COMMENT).await;

        assert_eq!(mock.calls_made(), 2, "deux triages, un par livraison");
        assert_eq!(
            mika2854_skipped_rows(&state).await.len(),
            2,
            "V9 — deux décisions, donc deux lignes d'audit : le registre \
             compte les événements, pas les tickets"
        );

        let db = state.agents.get("mika").unwrap().value().db.clone();
        let notes = db.search_events("Triage webhook").await.unwrap();
        assert_eq!(
            notes.len(),
            1,
            "V9 — une note par (ticket, jour), le doublon est bénin"
        );
        assert_eq!(
            notes[0].context.as_deref(),
            Some("accusé de réception"),
            "la première note gagne ; la seconde n'écrase rien"
        );
    }

    /// V8 — l'interrupteur de (h) désarmé, rien n'est lu et le tour a lieu.
    ///
    /// C'est l'état que ce vol **livre**, donc la seule ligne de la table de
    /// vérité qui décrive la production d'aujourd'hui. Le registre le nomme :
    /// sans `release = triage_disarmed`, un chiffrage lirait une absence
    /// d'économie sans pouvoir dire si c'est le désarmement ou l'escalade.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_v8_desarmee_la_classe_ne_lit_rien() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(false);
        let (_guard, events) = mika2680_capture();
        // Si le triage était consulté, il obtiendrait une note — donc ce
        // bouchon est ce qui rend l'assertion non vacante : un tour qui a lieu
        // ici ne peut pas l'être par un verdict d'escalade.
        let (state, mock) = mika2854_state("NOTE: accusé de réception");
        mika2675_run_on(&state, MIKA2854_COMMENT).await;

        assert!(mock.calls_made() >= 1, "le tour complet a lieu");
        assert!(mika2854_skipped_rows(&state).await.is_empty());

        let db = state.agents.get("mika").unwrap().value().db.clone();
        assert!(
            db.search_events("Triage webhook").await.unwrap().is_empty(),
            "V8 — désarmée, la classe n'écrit aucune note"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1);
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("triage_disarmed")
        );
    }

    /// AC7 — un ticket **avec** tâche de boucle passe par le chemin
    /// d'aujourd'hui, sans que le triage soit consulté.
    ///
    /// Le bouchon est le contrôle : il rendrait une note si on l'interrogeait.
    /// Le tour a lieu quand même, donc l'état du ticket est consulté **avant**
    /// le triage — ce qui est l'ordre qu'AC7 exige et que rien d'autre ne dit.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2854_ac7_une_tache_de_boucle_vivante_garde_le_chemin_dhier() {
        mika2680_warm_callsites().await;
        let _env = comment_triage::TriageEnvGuard::armed(true);
        let (_guard, events) = mika2680_capture();
        let (state, mock) = mika2854_state("NOTE: accusé de réception");
        mika2854_seed_issue_task(&state, MIKA2854_ISSUE_URL).await;
        mika2675_run_on(&state, MIKA2854_COMMENT).await;

        assert!(mock.calls_made() >= 1, "AC7 — le tour d'aujourd'hui a lieu");
        assert!(mika2854_skipped_rows(&state).await.is_empty());

        let db = state.agents.get("mika").unwrap().value().db.clone();
        assert!(
            db.search_events("Triage webhook").await.unwrap().is_empty(),
            "AC7 — aucune note : le triage n'a pas été consulté"
        );

        let charged = mika2680_events_named(&events, webhook_prefilter::WEBHOOK_TURN_CHARGED_EVENT);
        assert_eq!(charged.len(), 1);
        assert_eq!(
            charged[0].fields.get("release").map(String::as_str),
            Some("issue_task_active"),
            "la relâche distingue AC7 du désarmement et de l'escalade"
        );
    }

    // ---- mika#2876 — la chaîne complète d'un échec d'initialisation -------
    //
    // Le constat : `%` est un `Display`, et sur une erreur `anyhow` `Display`
    // ne rend que le contexte le plus externe. Trente-sept lignes « failed to
    // initialize agent » dans `/var/log/mika/server.log` ne portaient que
    // « failed to resolve [kg] config for agent mika-litha », jamais la cause.
    //
    // Ce test lit la ligne telle qu'un échec RÉEL l'émet : `init_agent` est
    // appelé pour de bon, sur un agent dont la config `[kg]` pointe vers un
    // `docs_root` absent, et c'est la ligne capturée qui est jugée — pas une
    // erreur reconstruite à la main.

    const MIKA2876_AGENT: &str = "mika-test-2876";

    /// Pose sur disque un agent dont le `docs_root` n'existe pas, et rend
    /// l'`AppState` capable de le résoudre.
    ///
    /// La clé d'API est écrite dans le `.env` **de l'agent**, jamais dans
    /// l'environnement du processus : depuis mika#2218 cette source est ajoutée
    /// en DERNIER par `Settings::load_for_agent`, donc elle gagne sur tout le
    /// reste, et le test n'a aucun état global à muter (`set_var` est `unsafe`
    /// en édition 2024 et sa portée déborderait sur les voisins). La valeur
    /// n'est pas de forme OAuth (`sk-ant-oat01-…`), donc `ClaudeClient::new`
    /// ne consulte pas `resolve_home_dir()`. Le `.env` fixe aussi le
    /// fournisseur, pour que la fixture ne dépende pas d'un `MIKA_LLM_PROVIDER`
    /// qui traînerait dans l'environnement de la suite.
    async fn mika2876_state() -> (AppState, tempfile::TempDir) {
        let global = tempfile::TempDir::new().unwrap();
        let agent_home = global.path().join("agents").join(MIKA2876_AGENT);
        std::fs::create_dir_all(&agent_home).unwrap();

        // Jamais créé : c'est la cause que le log doit nommer.
        let absent = global.path().join("absent-2876");
        std::fs::write(
            agent_home.join("identity.toml"),
            format!(
                "name = \"{MIKA2876_AGENT}\"\n\n[kg]\nenabled = true\ndocs_root = \"{}\"\n",
                absent.display()
            ),
        )
        .unwrap();
        std::fs::write(
            agent_home.join(".env"),
            "MIKA_LLM_PROVIDER=anthropic\nMIKA_ANTHROPIC_API_KEY=sk-ant-test-2876\n",
        )
        .unwrap();

        let mut state = test_state();
        state.global_home_dir = global.path().to_path_buf();
        state
            .dashboard_db
            .register_agent(MIKA2876_AGENT, MIKA2876_AGENT, agent_home.to_str().unwrap())
            .await
            .unwrap();
        (state, global)
    }

    /// AC1 + AC2 — le log d'un échec d'initialisation porte la cause interne.
    ///
    /// **Écart assumé au plan, à lire avant de « corriger » le site visé.** Le
    /// plan désignait `"failed to initialize agent, skipping"`. Ce `warn!`-là
    /// vit dans la boucle de démarrage de `run_server`, **hors**
    /// d'`init_agent` : un test qui appellerait `init_agent` directement
    /// recevrait son `Err` et n'émettrait aucune ligne — la capture serait
    /// vide et l'assertion « exactement une ligne » fausse pour la mauvaise
    /// raison. Les deux seules issues restantes étaient d'extraire un
    /// auxiliaire d'émission (refusé par le plan, KTD1) ou de rejouer le
    /// `warn!` dans le test (tautologique, refusé par KTD2). Le chemin
    /// paresseux de mika#1399 est un **vrai** site de production qui enveloppe
    /// `init_agent` et émet `"lazy agent construction failed"` ; les deux sites
    /// portent le même `format!("{e:#}")`, et seul celui-ci est atteignable
    /// sans démarrer un serveur complet. La garde de source de
    /// `canonical_tokens` couvre l'autre site, qu'aucun test comportemental ne
    /// voit.
    ///
    /// **Rouge-avant (AC2)** : avec `error = %e`, le champ capturé ne porte que
    /// « failed to resolve [kg] config for agent mika-test-2876 », et
    /// l'assertion sur « docs_root path does not exist » rougit.
    #[tokio::test]
    #[serial_test::serial]
    async fn mika2876_un_docs_root_absent_dit_sa_cause_dans_le_log() {
        let (state, _global) = mika2876_state().await;

        // Tour de chauffe : enregistre le callsite SANS abonné, pour que le
        // `rebuild_interest_cache()` d'`install_capturing_subscriber` puisse le
        // rallumer sous le nôtre. Même raison que `mika2680_warm_callsites` —
        // un callsite ne s'enregistre qu'à sa première atteinte, et son
        // `Interest` est alors décidé par le dispatcher du thread qui
        // l'enregistre. L'échec ne cache rien dans la carte des agents, donc le
        // second appel rejoue le chemin paresseux entier.
        assert!(state.resolve_agent(MIKA2876_AGENT).await.is_none());

        let (_guard, events) = mika2680_capture();
        assert!(
            state.resolve_agent(MIKA2876_AGENT).await.is_none(),
            "le comportement ne change pas : l'agent est toujours écarté"
        );

        let failures: Vec<Mika2680Event> = events
            .lock()
            .unwrap()
            .iter()
            .filter(|e| {
                e.fields.get("message").map(String::as_str)
                    == Some("lazy agent construction failed")
            })
            .cloned()
            .collect();
        assert_eq!(failures.len(), 1, "exactement une ligne d'échec");

        let error = failures[0]
            .fields
            .get("error")
            .expect("la ligne porte un champ `error`");
        assert!(
            error.contains("docs_root path does not exist"),
            "AC1 — la cause interne doit être dans le message, pas seulement le \
             contexte externe ; lu : {error}"
        );
        assert!(
            error.contains("failed to resolve [kg] config for agent"),
            "le contexte externe survit à l'aplatissement ; lu : {error}"
        );
        assert!(
            failures[0].fields.contains_key("agent"),
            "R3 — le champ structuré `agent` est inchangé"
        );
    }

    // ── mika#3194 AC1 ─────────────────────────────────────────────────────────

    /// **AC1** — un flux SSE ouvert ne retient pas l'arrêt gracieux.
    ///
    /// Le fait mesuré le 2026-11-29 à 17:14Z : `axum::serve` attend la fin de
    /// **chaque** connexion (axum 0.8.9, `serve/mod.rs:303`), les cinq TUI de la
    /// boucle gardent `tasks/stream` ouvert en permanence, et
    /// `server shut down cleanly` n'arrive jamais. Le superviseur OpenRC
    /// abandonne au bout de 5 s — son défaut est `SIGTERM/5`, sans `SIGKILL` —
    /// et le `restart` démarre un second moteur à côté du premier.
    ///
    /// **Sur un socket réel, et c'est une exigence et non une préférence.** Le
    /// harnais `oneshot::Service` de ce fichier n'a pas de transport : y lâcher
    /// un corps de réponse lâche le récepteur SSE directement, en processus. Le
    /// commentaire de doc d'[`a2a_stream_abandoned_mid_wait_never_starts_a_turn`]
    /// l'écrit en autant de mots — *« an in-process assertion must not be read
    /// as a network measurement »* — et c'est précisément la propriété réseau
    /// qui est en cause ici : ce qui retient le processus, c'est la connexion
    /// que `serve` comptabilise, pas le flux. Sans socket, ce test serait vert
    /// sur du code inchangé.
    ///
    /// Trois conséquences de ce choix, que l'absence de leur mention rendrait
    /// obscures :
    ///
    /// - **Pas de `tokio::time::pause()`.** Une horloge virtuelle mentirait au
    ///   socket et au `KeepAlive` ; l'échéance de 5 s ci-dessous est du temps
    ///   réel, et elle est généreuse — la version corrigée rend la main en
    ///   millisecondes, la version nue pend indéfiniment.
    /// - **`reqwest` est déjà une entrée de `[dependencies]`** du crate
    ///   (`Cargo.toml:42`), donc aucune dev-dépendance n'est ajoutée pour ce
    ///   test.
    /// - **L'écouteur est *servi*, jamais lâché**, donc ce test est hors du
    ///   périmètre de mika#2569 : la règle y vise un endpoint que *rien* ne
    ///   sert, obtenu par `bind(:0)` puis `drop`, et exige
    ///   `DeadEndpoint::reserve()`. Ici le port est tenu par `axum::serve`
    ///   pendant toute la durée de l'appel.
    ///
    /// **Portée : `tasks/stream` seul.** Les six autres flux sont tenus par la
    /// garde structurelle de [`sse_shutdown`], qui est un scan de source — donc
    /// une mesure de la *forme* du site, pas du transport. Six tests de bout en
    /// bout coûteraient ≈ 400 lignes et ne diraient toujours rien du huitième
    /// flux qu'un ticket futur ajoutera.
    #[tokio::test]
    async fn mika3194_un_flux_sse_ouvert_ne_retient_pas_larret() {
        let state = test_state();
        // Le jeton est cloné AVANT que l'état entre dans le routeur. La closure
        // d'arrêt l'annule comme la production annule son parent
        // `kg_shutdown_token` — ici le jeton de test est une racine, un test de
        // serveur n'ayant pas de ticks KG à embarquer.
        let token = state.sse_shutdown.clone();

        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("l'écouteur de test doit se lier");
        let addr = listener
            .local_addr()
            .expect("l'écouteur lié doit nommer son adresse");

        let (tx_arret, rx_arret) = tokio::sync::oneshot::channel::<()>();
        let service = tokio::spawn(async move {
            axum::serve(listener, test_app(state))
                .with_graceful_shutdown(async move {
                    let _ = rx_arret.await;
                    token.cancel();
                })
                .await
        });

        // La TUI : un GET dont la `Response` est **gardée vivante** pour toute
        // la suite du test. C'est tout le défaut en une variable — une TUI ne
        // ferme jamais ce flux, et le `KeepAlive` du handler fait qu'elle n'a
        // aucune raison de le faire.
        let flux = reqwest::Client::new()
            .get(format!("http://{addr}/api/v1/dashboard/tasks/stream"))
            .header("authorization", "Bearer test-token-secret")
            .send()
            .await
            .expect("le flux SSE doit s'ouvrir");
        assert!(
            flux.status().is_success(),
            "le flux n'est pas ouvert, donc le test ne mesure rien : {}",
            flux.status()
        );

        tx_arret
            .send(())
            .expect("la closure d'arrêt doit encore écouter");

        let issue = tokio::time::timeout(Duration::from_secs(5), service)
            .await
            .expect(
                "ROUGE-AVANT : `axum::serve` ne rend pas la main tant qu'un client tient \
                 `tasks/stream` ouvert (mika#3194). En production le superviseur OpenRC \
                 abandonne à 5 s et démarre un second moteur sur le même port.",
            );
        issue
            .expect("la tâche de service ne doit pas paniquer")
            .expect("`axum::serve` doit rendre `Ok`");

        drop(flux);
    }
}
