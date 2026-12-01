use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use dashmap::DashMap;
use mika_a2a::streaming::StreamEvent;
use mika_common::agent;
use mika_common::config::Settings;
use mika_common::embedding::EmbeddingClient;
use mika_common::github_app::GitHubApp;
use mika_common::home;
use mika_common::llm::LlmProvider;
use secrecy::SecretString;
use tokio::sync::{OnceCell, broadcast};

use crate::async_db::AsyncDatabase;
use crate::kg::config::KgAgentConfig;
use crate::mcp::McpManager;
use crate::server::webhook_queue::DeferredWebhook;
use crate::server::webhook_queue_v2::WebhookQueue;
use crate::skills::SkillRegistry;
use crate::task_engine::{TaskDispatcher, TaskEngine};
use crate::tools::ToolRegistry;

/// Per-agent state bundle. Each agent gets its own DB, skills, task engine, and lock.
/// Always used behind `Arc<AgentState>` — does not need Clone.
pub struct AgentState {
    pub db: AsyncDatabase,
    pub skills: std::sync::Mutex<Arc<SkillRegistry>>,
    pub skills_dirty: Arc<AtomicBool>,
    /// Cross-turn skill-authoring nudge state (mika#1583). Shared across all of
    /// an agent's turn types; threaded into the conversation loop by reference on
    /// `AgentParams` (same pattern as `skills_dirty`). Phase 1 only increments/
    /// injects in conversation mode.
    pub skill_nudge: Arc<crate::agent_loop::skill_nudge::SkillNudgeState>,
    pub task_engine: Arc<tokio::sync::Mutex<TaskEngine>>,
    pub dispatcher: Arc<TaskDispatcher>,
    pub agent_lock: Arc<tokio::sync::Mutex<()>>,
    /// Bounded wait line for the two `/a2a/{agent}` lock gates (mika#2163).
    ///
    /// Sized once at init from `effective_a2a_queue_max_depth()`. A permit is a
    /// caller's place in the queue for `agent_lock`, held for the duration of the
    /// **wait** and released the instant the lock is acquired — never for the
    /// turn, or a wait and an execution would count against the same bound. Sits
    /// next to `agent_lock` because the two are read together: the lock decides
    /// that turns are serial, this decides what happens to everyone else
    /// meanwhile. See `server::a2a_wait_queue`.
    pub a2a_wait_slots: Arc<tokio::sync::Semaphore>,
    pub home_dir: PathBuf,
    pub embedding_client: Option<EmbeddingClient>,
    pub mcp_manager: Option<McpManager>,
    /// Per-agent settings loaded via `Settings::load_for_agent(global_home, agent_home)`.
    /// Ensures callback/heartbeat/reflection turns use the agent's LLM provider config,
    /// not the global default. See #323.
    pub settings: Settings,
    /// Per-agent LLM provider built from `self.settings`.
    pub llm: Arc<dyn LlmProvider>,
    /// GitHub App authentication manager (optional). When present, installation
    /// tokens are preferred over `MIKA_GITHUB_TOKEN` PAT for agent operations.
    pub github_app: Option<Arc<GitHubApp>>,
    /// In-memory queue of deferred GitHub webhooks awaiting callback completion (#528).
    /// Webhooks targeting a task with an in-flight callback are held here until
    /// the callback completes or the 60s timeout expires.
    pub webhook_queue: Arc<tokio::sync::Mutex<Vec<DeferredWebhook>>>,
    /// Bounded webhook queue with backpressure + coalescing (mika#1870). The
    /// uniform ingestion queue for `POST /message`; a single per-agent drain
    /// worker is the sole consumer. Distinct from `webhook_queue` above (mika#528
    /// deferral, a different mechanism). Constructed in `init_agent` from
    /// `effective_webhook_queue_*()` config.
    pub webhook_queue_v2: Arc<WebhookQueue>,
    /// `synchronize` retenus par l'anti-rebond (mika#2671 phase B), un par PR.
    /// Vidé au redémarrage ; la reprise passe par le registre
    /// `qa_pr_sync_observed` (`handlers::recover_held_syncs`).
    pub sync_debounce: Arc<crate::server::sync_debounce::SyncDebounce>,
    /// Per-agent KG configuration resolved at init time (#778). `Disabled` skips
    /// all KG subsystem construction; `Enabled` provides the validated docs_root
    /// and precomputed docs_root_hash for the three KG startup loops.
    pub kg_config: KgAgentConfig,
    /// Agent tier resolved ONCE at `init_agent` time from `MIKA_AGENT_TIER`
    /// (mika#1962). Every `ToolContext` for this agent reads the tier from
    /// here rather than calling `AgentTier::from_env()` per construction.
    ///
    /// **Why cached.** The env var is process-global and mutable: a K8s
    /// ConfigMap edit, a systemd drop-in change, or a `docker exec` can change
    /// what `from_env()` returns while agents are running. Re-reading it per
    /// turn would let a family being silently start answering under operator
    /// semantics mid-lifetime, while its on-disk persona and allowlist still
    /// say family. Reading once at init fixes the tier for the container's
    /// lifetime, which is the contract the provisioning model already assumes
    /// (`write_default_if_missing` never rewrites a persona either).
    ///
    /// Composes with `server::tier_guard`: the guard fails startup when disk
    /// and env disagree at boot; this field guarantees the agents that did
    /// start stay consistent afterwards.
    ///
    /// Setting `MIKA_AGENT_TIER` on an already-running process has no effect
    /// by design. Deploy discipline is to set it before first startup.
    pub tier: mika_common::home::AgentTier,
    /// Deployment resolved ONCE at `init_agent` time from `MIKA_DEPLOYMENT`
    /// (mika#2290). Same contract and same reason as `tier` above: the hosting
    /// mode is a fact the provisioner poses before the first startup, so
    /// re-reading it per turn would buy nothing and would let a mid-runtime env
    /// change flip a running agent's privacy answer. Threaded to every
    /// `ToolContext` and to both prompt builders.
    pub deployment: mika_common::home::Deployment,
    /// Canonical session ID for singleton agents (mika#1401). `Some` when the
    /// agent's `identity.toml` sets `[session] singleton = true` — the `/send`
    /// handler then reuses this one session instead of minting a UUID per message.
    /// `None` for normal agents (default: fresh session per message). Resolved
    /// once at `init_agent` time from the agent's identity.
    pub canonical_session_id: Option<String>,
    /// The LLM budget and model this agent was initialized under (mika#2457).
    ///
    /// Resolved ONCE at `init_agent`, from the same call that emits
    /// `llm_budget_resolved`, and **never recalculated** — the same
    /// *not hot-swappable* contract as [`Self::tier`] (mika#1962) and
    /// [`Self::deployment`] (mika#2290), for the same reason: this is the state
    /// the agent **runs under**, not the state the disk carries now.
    ///
    /// **The freeze is the property, and its cost is made legible rather than
    /// hidden.** A frozen record answers *"under what is this agent running?"*
    /// and never *"what does the disk say at this instant?"*. The two coincide
    /// unless someone edited the `config.toml` since boot — which is exactly the
    /// out-of-repo drift mika#2328 measured on mika-qa, and the branch mika#2457
    /// judges most likely for mika-arch. Hence `resolved_at` on the record: the
    /// two questions stay distinguishable by date instead of being conflated.
    ///
    /// Read by `GET /api/v1/agents/{id}/budget`, which serves it verbatim. That
    /// route deliberately does **not** re-read the disk: recomputing there would
    /// report the *reader's* process environment, which is mika#2304's defect
    /// one field over — a value asserting a setting that is not in force, with
    /// the authority of a measurement.
    pub budget_record: Arc<mika_common::llm::ResolvedBudgetRecord>,
    /// Whether this agent runs the model `well_known_agents.rs` declares for it
    /// (mika#2473 D1). Established ONCE at `init_agent`, from the same
    /// [`Self::budget_record`] the line above freezes, and **never**
    /// recalculated — a sibling of the record, not a field of it (KTD3): the
    /// record has a single constructor and knows nothing about well-known
    /// agents, while this comparison needs the compiled-in constant.
    ///
    /// `NotApplicable` for every agent whose spec carries no `config_toml` —
    /// nothing was declared, so nothing can be out of phase. That word is not a
    /// quiet `in_sync`: answering "in phase" about a comparison that never
    /// happened is a false statement made with authority.
    ///
    /// **It reports; it never refuses (KTD1).** The drift this fleet carries is
    /// a sequence of dated operator decisions in three `config.toml` files;
    /// laying the fleet down over a *valid* configuration would make
    /// `budget_guard` — which refuses an *invalid* pair — the model of a guard
    /// that refuses a correct one. Restoring the file, recalibrating the agent,
    /// or reconciling the constant (mika#2472) is the operator's call, and this
    /// is the fact they need in hand.
    ///
    /// Served verbatim by `GET /api/v1/agents/{id}/budget` beside `budget`, and
    /// frozen for the same reason: re-comparing at request time would read the
    /// *reader's* process environment and report a drift, or an absence of one,
    /// that is not the one this agent runs under.
    pub model_drift: Arc<mika_common::llm::ModelDriftCheck>,
}

/// Shared application state for the Axum HTTP server.
///
/// All fields are Clone-able (owned or Arc-wrapped) so Axum can share
/// state across handler tasks.
#[derive(Clone)]
pub struct AppState {
    /// Per-agent state, keyed by agent name (e.g. "mika", "work").
    /// Each AgentState is Arc-wrapped so handler clones are a cheap atomic increment
    /// instead of 3 heap allocations (PathBuf + EmbeddingClient strings).
    /// DashMap allows lazy-insertion of agents created after server startup (#1399).
    pub agents: Arc<DashMap<String, Arc<AgentState>>>,
    /// Default agent name (resolved from active_agent file).
    pub default_agent: String,
    pub tools: Arc<ToolRegistry>,
    pub ready: Arc<AtomicBool>,
    pub internal_token: SecretString,
    /// Separate bearer token for read-only dashboard API routes.
    /// If `None`, dashboard routes accept only `internal_token` (backwards compat).
    pub dashboard_token: Option<SecretString>,
    pub gateway_url: String,
    pub startup_time: std::time::Instant,
    pub http_client: reqwest::Client,
    pub brave_api_key: Option<String>,
    pub github_token: Option<String>,
    /// GitHub App authentication manager (optional, shared across agents).
    pub github_app: Option<Arc<GitHubApp>>,
    pub global_home_dir: PathBuf,
    pub settings: Settings,
    /// Unscoped database handle for dashboard API endpoints (cross-agent queries).
    pub dashboard_db: AsyncDatabase,
    /// Serializes investigation agent runs (independent of per-agent locks).
    pub investigation_lock: Arc<tokio::sync::Mutex<()>>,
    /// Lazily initialized investigation tool registry.
    pub investigation_tools: Arc<OnceCell<Arc<ToolRegistry>>>,
    /// Runtime toggle for the embedded dashboard (initialized from `settings.dashboard_enabled`).
    pub dashboard_enabled: Arc<AtomicBool>,
    /// Active A2A task broadcasters for SSE streaming (keyed by task ID).
    pub a2a_broadcasters: Arc<DashMap<String, broadcast::Sender<StreamEvent>>>,
    /// Session-scoped PR review dedup map (#821). Outer key: session_id,
    /// inner set: PR dedup keys. Prevents duplicate `gh pr review` calls
    /// across turns within the same session. Evicted at `end_session()` callsites.
    pub pr_reviews_posted: Arc<DashMap<String, std::collections::HashSet<String>>>,
    /// Throttle state for `rate_limit_trip` audit emission (mika#1710 AC3). Keyed by
    /// agent name → last emit instant. When the per-agent concurrency-1 lock rejects a
    /// message with 429 ("agent busy"), we emit an audit event so the trip is visible
    /// to the orchestrator — but throttled to at most one row per agent per
    /// `RATE_LIMIT_TRIP_AUDIT_INTERVAL` so a flood does not itself write tens of
    /// thousands of audit rows.
    pub rate_limit_audit_last: Arc<DashMap<String, std::time::Instant>>,
    /// Throttle state for the five `webhook_queue_*` audit events (mika#1870 AC5).
    /// Keyed `"{agent}:{action}"` → last emit instant. Same 1/sec/action/agent
    /// throttle shape as `rate_limit_audit_last` so a burst does not itself flood
    /// the audit table.
    pub webhook_queue_audit_last: Arc<DashMap<String, std::time::Instant>>,
    /// Throttle state for the two `a2a_queue_*` audit events (mika#2163 AC8).
    /// Keyed `"{agent}:{action}"` → last emit instant, same 1/sec/action/agent
    /// shape as `webhook_queue_audit_last`. Separate map so a burst of A2A
    /// refusals and a burst of webhook drops cannot throttle each other.
    pub a2a_queue_audit_last: Arc<DashMap<String, std::time::Instant>>,
    /// Parent cancellation token for the per-agent webhook drain workers
    /// (mika#1870). Stored here so lazy-resolved agents (`resolve_agent`, #1399)
    /// can spawn a worker with a child token. Cancelled at server shutdown
    /// alongside `kg_shutdown_token`.
    pub webhook_queue_shutdown: tokio_util::sync::CancellationToken,
    /// Annulé au début de la fermeture gracieuse — jeton d'**enfant** de
    /// `kg_shutdown_token`, donc littéralement « le même signal d'annulation que
    /// les ticks KG » (mika#3194 AC1), et non un quatrième frère qu'un futur
    /// éditeur pourrait oublier d'annuler. Le seul site d'annulation reste
    /// `kg_shutdown_token.cancel()`, première instruction de la closure de
    /// `with_graceful_shutdown`.
    ///
    /// C'est le **premier** jeton d'arrêt visible depuis un handler HTTP : les
    /// trois frères sont des locales de `run_server`, et `webhook_queue_shutdown`
    /// ci-dessus n'est lu que pour engendrer des jetons d'enfant de worker.
    /// Avant ce champ, aucun handler ne pouvait savoir que l'arrêt était en
    /// cours — et un flux SSE qui ne le sait pas retient le processus entier,
    /// parce qu'`axum::serve` attend la fin de chaque connexion.
    ///
    /// **Son seul lecteur est [`crate::server::sse_shutdown::until_shutdown`]**,
    /// par lequel passe tout flux SSE du serveur ; une garde structurelle de ce
    /// module le tient, allowlist livrée vide.
    pub sse_shutdown: tokio_util::sync::CancellationToken,
    /// Permission-decision coordination surface (mika#1733 sub-C AC1). Shared
    /// broadcast channel + pending-decision map. See
    /// `crates/mika-agent/docs/permission-decision-protocol-2026-07-06.md § AC1`.
    pub permissions_channel: Arc<super::permissions_stream::PermissionsChannel>,
    /// Task-event live stream broadcast surface (mika#1732). Per-process
    /// broadcast channel carrying `TaskEventFrame` lifecycle events. Wire
    /// only in v1 — the emission-from-transition-sites plumbing lands in a
    /// follow-up ticket. See
    /// `crates/mika-agent/docs/tasks-event-stream-frame-catalog-2026-07-10.md`.
    pub task_events_channel: Arc<super::tasks_stream::TaskEventsChannel>,
    /// Ce qui lance une équipe pour `POST /api/v1/teams/{name}/runs`
    /// (mika#1727 V4-a). La valeur de production est [`SpiritTeamLauncher`] ;
    /// les tests mutent ce champ pour y poser un lanceur scripté.
    pub team_launcher: Arc<dyn TeamLauncher>,
}

impl AppState {
    /// Resolve the AgentState for a given agent name.
    /// Falls back to the default agent if the name is empty.
    /// Returns an Arc clone (cheap atomic increment) instead of a reference,
    /// so callers don't need to clone the inner AgentState.
    ///
    /// On cache miss, checks if the agent exists on disk (identity.toml) AND
    /// has a DB row. If so, lazy-constructs the AgentState via `init_agent`
    /// and inserts it into the map (#1399). Subsequent calls hit the fast path.
    pub async fn resolve_agent(&self, name: &str) -> Option<Arc<AgentState>> {
        let effective = if name.is_empty() {
            &self.default_agent
        } else {
            name
        };
        let normalized = agent::normalize_agent_name(effective);

        // Fast path: already in the map.
        if let Some(r) = self.agents.get(&normalized) {
            return Some(r.value().clone());
        }

        // Slow path: lazy-construct from disk + DB (#1399).
        let agent_home = home::resolve_agent_home(&self.global_home_dir, &normalized);
        if !agent_home.join("identity.toml").exists() {
            return None;
        }
        self.dashboard_db
            .get_agent_with_stats(&normalized)
            .await
            .ok()
            .flatten()?;

        // mika#1962 — the boot guard scanned `agents/` once, in `run_server`;
        // this agent may have appeared since. Re-check it before constructing,
        // or an agent bootstrapped from a shell carrying MIKA_AGENT_TIER=family
        // gets served under this process's (operator) tier, silently. Decline
        // the agent rather than propagating: one drifted agent is not a reason
        // to stop serving the healthy ones.
        let tier = mika_common::home::AgentTier::from_env();
        if let Err(e) =
            crate::server::tier_guard::check_agent_tier_consistency(&agent_home, &normalized, tier)
        {
            tracing::error!(
                agent = %normalized,
                error = %e,
                "refusing to lazy-resolve agent: family-tier provisioning drift"
            );
            return None;
        }

        // Construct via the same factory as startup.
        let embedding_client = self.settings.make_embedding_client();
        match super::init_agent(
            &normalized,
            &agent_home,
            &self.global_home_dir,
            &self.tools,
            &self.gateway_url,
            &self.internal_token,
            &self.http_client,
            embedding_client,
            self.brave_api_key.clone(),
            self.settings.disable_bundled_skills,
            self.pr_reviews_posted.clone(),
        )
        .await
        {
            Ok(agent_state) => {
                // mika#1758: attach the per-process task-event broadcast
                // channel BEFORE inserting into the agents map so any
                // lifecycle transition that fires immediately after (e.g.,
                // during webhook-drain-worker spawn below) reaches the wire.
                agent_state
                    .db
                    .set_task_events_channel(self.task_events_channel.clone());
                let agent_state = Arc::new(agent_state);
                self.agents.insert(normalized.clone(), agent_state.clone());
                tracing::info!(
                    agent = normalized.as_str(),
                    event = "agent_resolved_lazily",
                    "lazy-constructed agent state for dashboard access"
                );
                // Spawn the per-agent webhook drain worker for the newly-resolved
                // agent (mika#1870 AC4). Child of the shared parent token, so it
                // is cancelled with the rest at shutdown.
                crate::server::handlers::spawn_webhook_drain_worker(
                    self.clone(),
                    agent_state.clone(),
                    self.webhook_queue_shutdown.child_token(),
                );
                tracing::info!(
                    agent = normalized.as_str(),
                    event = "webhook_queue_worker_spawned",
                    "spawned webhook drain worker for lazily-resolved agent"
                );
                Some(agent_state)
            }
            Err(e) => {
                // mika#2876 — même raison qu'au site de démarrage
                // (`server/mod.rs`, boucle d'init) : `%` est un `Display`, donc
                // seul le contexte le plus externe de l'erreur `anyhow` est
                // rendu. `{e:#}` aplatit la chaîne `source()` entière. Message,
                // champs et niveau inchangés.
                let chain = format!("{e:#}");
                tracing::warn!(
                    agent = normalized.as_str(),
                    error = %chain,
                    "lazy agent construction failed"
                );
                None
            }
        }
    }
}

impl std::fmt::Debug for AppState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AppState")
            .field("internal_token", &"[REDACTED]")
            .field(
                "dashboard_token",
                &self.dashboard_token.as_ref().map(|_| "[REDACTED]"),
            )
            .field("gateway_url", &self.gateway_url)
            .field("default_agent", &self.default_agent)
            .field(
                "agents",
                &self
                    .agents
                    .iter()
                    .map(|r| r.key().clone())
                    .collect::<Vec<_>>(),
            )
            .field("dashboard_db", &"AsyncDatabase(unscoped)")
            // Un trait objet n'est pas `Debug` : le champ est nommé par un
            // littéral plutôt qu'omis, pour qu'il se voie dans la sortie.
            .field("team_launcher", &"<dyn TeamLauncher>")
            .finish_non_exhaustive()
    }
}

// ── Le lanceur d'équipe (mika#1727 V4-a) ──────────────────────────────────

/// Les arguments d'un lancement d'équipe, tels que la route les a résolus.
///
/// `tier` et `deployment` voyagent **ici**, et c'est la décision : ils sont
/// portés par [`AgentState`] et non par [`AppState`] — il n'existe pas de tier
/// « du serveur ». Les figer dans le lanceur de production au démarrage
/// mentirait sur un agent résolu paresseusement plus tard (#1399), et le
/// lanceur étant un *champ* de l'`AppState`, il ne peut pas appeler
/// `resolve_agent` lui-même. C'est donc la route qui résout l'agent par défaut
/// et transmet son autorité — exactement la doctrine inscrite sur
/// `teams::run_team` : l'appelant fournit son autorité cachée (mika#1962,
/// mika#2290).
pub struct TeamLaunchRequest {
    pub team_name: String,
    pub goal: String,
    pub reference_run_id: Option<String>,
    pub tier: home::AgentTier,
    pub deployment: home::Deployment,
}

/// Ce que la route `POST /api/v1/teams/{name}/runs` appelle pour lancer un run.
///
/// **Un trait, pas une closure.** Le lanceur scripté des tests porte de l'état
/// (le scénario d'événements, le compte de lancements, l'attestation
/// d'achèvement, le mode d'erreur) ; un trait le porte dans sa struct, là où un
/// `Arc<dyn Fn(…) -> BoxFuture>` l'enfermerait dans un `Arc<Mutex<…>>` capturé.
/// Et c'est l'idiome du dépôt pour l'injection de déterminisme
/// (`MessageSender`, `LlmProvider`).
#[async_trait::async_trait]
pub trait TeamLauncher: Send + Sync {
    async fn launch(
        &self,
        req: TeamLaunchRequest,
        events: crate::teams::types::TeamEventCallback,
    ) -> anyhow::Result<crate::teams::types::TeamRun>;
}

/// La valeur de production : elle appelle `teams::run_team` avec les arguments
/// de l'outil `run_team` de spirit (`tools/run_team.rs` l. 128-139, critère 6).
pub struct SpiritTeamLauncher {
    pub global_home_dir: PathBuf,
    pub settings: Settings,
    pub github_app: Option<Arc<GitHubApp>>,
}

#[async_trait::async_trait]
impl TeamLauncher for SpiritTeamLauncher {
    async fn launch(
        &self,
        req: TeamLaunchRequest,
        events: crate::teams::types::TeamEventCallback,
    ) -> anyhow::Result<crate::teams::types::TeamRun> {
        // Sa **propre** base, ouverte puis `shutdown()`ée ici comme le fait
        // l'outil : un run d'équipe est long, et le faire passer par la poignée
        // de l'agent servi lui ferait partager son canal `mpsc(512)`.
        let db_path = home::container_db_path(&self.global_home_dir);
        let team_db = AsyncDatabase::new(crate::db::Database::open(&db_path)?);
        let result = crate::teams::run_team(
            &req.team_name,
            &req.goal,
            &self.global_home_dir,
            &self.settings,
            Some(events),
            team_db.clone(),
            // Seul argument que l'outil fixe à `None` et que le corps de la
            // requête HTTP porte : il est au périmètre de ce vol.
            req.reference_run_id.as_deref(),
            self.github_app.clone(),
            // `None` **comme l'outil**, bien que l'`AppState` en porte un :
            // brancher la dédup de revues de PR (#821) sur ce chemin serait un
            // changement de la logique des équipes, hors périmètre. Ce n'est
            // pas un oubli.
            None,
            req.tier,       // mika#1962 — l'autorité vient de l'appelant
            req.deployment, // mika#2290 — idem, pour le sol d'hébergement
        )
        .await;
        team_db.shutdown();
        result
    }
}
