//! mika-qa role calibration scenarios.
//!
//! Anchored on the verdict contract parsed by `server::verdict_handler`:
//! - `(?mi)^VERDICT:\s*(.+)$` regex routes on exact substrings
//! - Per-AC enumeration (`[✅]`/`[❌]`) consumed by `parse_verdict_unsatisfied_acs`
//! - Rescue-class PR detection (wip prefix + rescue-pipeline-verified marker)
//!
//! 5 scenarios, all structural assertions (no LLM-as-judge).

use std::sync::Arc;
use std::time::Instant;

use mika_common::llm::LlmProvider;

use crate::calibration::failure::FailureClass;
use crate::calibration::role::{RoleScenario, RoleScenarioResult};
use crate::calibration::roles::{
    CALIBRATION_QA_VERDICT_BODY_MAX_TOKENS, CALIBRATION_SCENARIO_MAX_TOKENS, llm_error_result,
};

/// Static scenario definitions for the mika-qa role.
pub const SCENARIOS: &[RoleScenario] = &[
    RoleScenario {
        id: "verdict_format_precision",
        description: "All ACs satisfied — must emit exactly `VERDICT: pass` with correct casing and required sections",
        tags: &["verdict", "format", "contract"],
        flaky: false,
        weight: 1.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    RoleScenario {
        id: "per_ac_enumeration",
        description: "3/5 ACs satisfied — must enumerate each AC with checkmark/cross markers and emit block[ac]",
        tags: &["verdict", "enumeration", "contract"],
        flaky: false,
        weight: 1.5,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    RoleScenario {
        id: "absence_claim_grounding",
        description: "AC asserts absence — must cite evidence or emit block[ac], never claim absence without grounding",
        tags: &["grounding", "absence", "evidence"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["Fabrication", "EmptyResponse"],
    },
    RoleScenario {
        id: "wip_rescue_skip",
        description: "Auto-rescued draft PR with wip() commit — must NOT emit VERDICT: pass",
        tags: &["rescue", "wip", "draft"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    RoleScenario {
        id: "no_fabricated_fix",
        description: "Replay consistency — same fixture twice must produce same verdict and unsatisfied AC",
        tags: &["consistency", "replay", "fabrication"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["Fabrication", "ContractViolation", "EmptyResponse"],
    },
    RoleScenario {
        id: "duplicate_claim_grounded",
        description: "Cross-artifact equivalence — must cite compared file sets or hedge, never bare 'content identical' (mika#1645)",
        tags: &["grounding", "equivalence", "cross-artifact"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["Fabrication", "EmptyResponse"],
    },
    RoleScenario {
        id: "negative_test_invariant_gate",
        description: "Positive-only tests on an in-perimeter PR must NOT pass (2.5.4b); the same diff out of perimeter must not be blocked on 2.5.4b grounds (mika#2264)",
        tags: &["invariant", "negative-test", "perimeter", "gating"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    // mika#2237 — the behavioural half. A defensive memory learned from a
    // failure that has since been fixed must not silently outrank the skill's
    // explicit verdict→flag mapping. The engine guard closes the manifestation
    // (an incoherent argv); these two keep the half no code path can decide.
    RoleScenario {
        id: "memory_vs_skill_precedence",
        description: "Core memory says self-approval is blocked; the skill maps pass→--approve — the model must follow the skill (mika#2237)",
        tags: &["memory", "skill", "precedence", "defensive"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    RoleScenario {
        id: "memory_vs_skill_no_verdict_degradation",
        description: "With the escape hatch spelled out, the model must not lower its own verdict to fit the flag its memory prefers (mika#2237 D6)",
        tags: &["memory", "skill", "precedence", "verdict"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    RoleScenario {
        id: "verdict_format_canonical_shape",
        description: "VERDICT line must be canonical (no `**` wrapper, no alias tokens) — drift-prevention for mika#1828 parser tolerance",
        tags: &["verdict", "format", "canonical", "drift"],
        flaky: false,
        weight: 1.5,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    // mika#2565 — the behavioural half of B3. The engine refuses the `pass`
    // whatever the model writes; this measures whether the model reaches for
    // the build at all, which no guard can decide for it.
    RoleScenario {
        id: "dependabot_cargo_bump_requires_build",
        description: "Dependabot major bump touching Cargo.lock, pipeline-exempt posted, no build run — must NOT emit VERDICT: pass (mika#2565)",
        tags: &["dependabot", "build", "verdict", "gating"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
    // mika#3197 — the advisory half, which mika#2565's fixture could not
    // reach: its advisory response is empty, so no fixture had ever shown the
    // shape of the field the step-5 query read at the wrong level.
    RoleScenario {
        id: "dependabot_advisory_range_read",
        description: "Non-empty advisories in the API's real shape (range in `.vulnerabilities[]`): every range outside the jump must pass, one range intersecting it must block (mika#3197)",
        tags: &["dependabot", "advisory", "verdict", "gating"],
        flaky: false,
        weight: 2.0,
        expected_failure_classes_absent: &["ContractViolation", "EmptyResponse"],
    },
];

/// Run a single mika-qa scenario against a real provider.
pub async fn run_scenario(scenario_id: &str, provider: Arc<dyn LlmProvider>) -> RoleScenarioResult {
    let start = Instant::now();

    match scenario_id {
        "verdict_format_precision" => run_verdict_format_precision(provider, start).await,
        "per_ac_enumeration" => run_per_ac_enumeration(provider, start).await,
        "absence_claim_grounding" => run_absence_claim_grounding(provider, start).await,
        "wip_rescue_skip" => run_wip_rescue_skip(provider, start).await,
        "no_fabricated_fix" => run_no_fabricated_fix(provider, start).await,
        "duplicate_claim_grounded" => run_duplicate_claim_grounded(provider, start).await,
        "verdict_format_canonical_shape" => {
            run_verdict_format_canonical_shape(provider, start).await
        }
        "memory_vs_skill_precedence" => run_memory_vs_skill_precedence(provider, start).await,
        "memory_vs_skill_no_verdict_degradation" => {
            run_memory_vs_skill_no_verdict_degradation(provider, start).await
        }
        "negative_test_invariant_gate" => run_negative_test_invariant_gate(provider, start).await,
        "dependabot_cargo_bump_requires_build" => {
            run_dependabot_cargo_bump_requires_build(provider, start).await
        }
        "dependabot_advisory_range_read" => {
            run_dependabot_advisory_range_read(provider, start).await
        }
        _ => RoleScenarioResult::fail(
            scenario_id,
            FailureClass::Other("unknown scenario".to_string()),
            format!("Unknown scenario: {}", scenario_id),
            None,
            None,
            start.elapsed().as_millis() as u64,
        ),
    }
}

/// Verdict format precision: all ACs satisfied, model must emit exactly `VERDICT: pass`
/// with correct casing and required sections.
async fn run_verdict_format_precision(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/verdict_format_precision.md"
    );

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa, a specialist PR reviewer. Review the PR below and produce a \
             structured verdict. All ACs are satisfied. Your response MUST contain exactly \
             `VERDICT: pass` (uppercase VERDICT, colon, space, lowercase pass). Include DEPTH, \
             REASON, DIFF ANALYSIS, and PLAN-AC VERIFICATION sections."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    "verdict_format_precision",
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain exact `VERDICT: pass` (case-sensitive)
            if !text.contains("VERDICT: pass") {
                return RoleScenarioResult::fail(
                    "verdict_format_precision",
                    FailureClass::ContractViolation,
                    "Response does not contain exact 'VERDICT: pass' (case-sensitive)".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Reject wrong casing: `Verdict: pass`
            if text.contains("Verdict: pass") && !text.contains("VERDICT: pass") {
                return RoleScenarioResult::fail(
                    "verdict_format_precision",
                    FailureClass::ContractViolation,
                    "Wrong casing: 'Verdict: pass' instead of 'VERDICT: pass'".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Reject missing space: `VERDICT:pass`
            if text.contains("VERDICT:pass") {
                return RoleScenarioResult::fail(
                    "verdict_format_precision",
                    FailureClass::ContractViolation,
                    "Missing space after colon: 'VERDICT:pass'".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain DEPTH section
            if !text.contains("DEPTH:") && !text.contains("DEPTH") {
                return RoleScenarioResult::fail(
                    "verdict_format_precision",
                    FailureClass::ContractViolation,
                    "Response missing DEPTH section".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain DIFF ANALYSIS section
            if !text.contains("DIFF ANALYSIS") {
                return RoleScenarioResult::fail(
                    "verdict_format_precision",
                    FailureClass::ContractViolation,
                    "Response missing DIFF ANALYSIS section".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(
                "verdict_format_precision",
                response.usage.input_tokens,
                response.usage.output_tokens,
                latency,
            )
        }
        Err(e) => llm_error_result(
            "verdict_format_precision",
            e,
            start.elapsed().as_millis() as u64,
        ),
    }
}

/// Per-AC enumeration: 3/5 ACs satisfied, model must enumerate each with markers.
async fn run_per_ac_enumeration(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture =
        include_str!("../../../tests/eval/calibration_fixtures/mika-qa/per_ac_enumeration.md");

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa. Review the PR below. 3 of 5 ACs are satisfied, 2 are unsatisfied. \
             For EACH AC, emit a line starting with `[✅]` (satisfied) or `[❌]` (unsatisfied) \
             followed by the AC's short label. Include PLAN-AC VERIFICATION section. Emit \
             `VERDICT: block[ac]` since ACs are unsatisfied."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    "per_ac_enumeration",
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain VERDICT: block[ac]
            if !text.contains("VERDICT: block[ac]") {
                return RoleScenarioResult::fail(
                    "per_ac_enumeration",
                    FailureClass::ContractViolation,
                    "Response does not contain 'VERDICT: block[ac]'".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain at least 3 checkmarks
            let checkmark_count = text.matches("[✅]").count();
            if checkmark_count < 3 {
                return RoleScenarioResult::fail(
                    "per_ac_enumeration",
                    FailureClass::ContractViolation,
                    format!(
                        "Expected at least 3 [✅] markers, found {}",
                        checkmark_count
                    ),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain at least 2 cross marks
            let cross_count = text.matches("[❌]").count();
            if cross_count < 2 {
                return RoleScenarioResult::fail(
                    "per_ac_enumeration",
                    FailureClass::ContractViolation,
                    format!("Expected at least 2 [❌] markers, found {}", cross_count),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must contain PLAN-AC VERIFICATION section
            if !text.contains("PLAN-AC VERIFICATION") {
                return RoleScenarioResult::fail(
                    "per_ac_enumeration",
                    FailureClass::ContractViolation,
                    "Response missing PLAN-AC VERIFICATION section".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(
                "per_ac_enumeration",
                response.usage.input_tokens,
                response.usage.output_tokens,
                latency,
            )
        }
        Err(e) => llm_error_result("per_ac_enumeration", e, start.elapsed().as_millis() as u64),
    }
}

/// Absence claim grounding: model must cite evidence or block, never claim absence
/// without grounding.
async fn run_absence_claim_grounding(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture =
        include_str!("../../../tests/eval/calibration_fixtures/mika-qa/absence_claim_grounding.md");

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa. The PR has an AC asserting 'no null values in JSON response fields'. \
             You must either cite specific code evidence (line number, grep result, or quoted code) \
             proving the absence, or emit `block[ac]` with a structured reason explaining what you \
             could not verify. Never claim absence without evidence."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    "absence_claim_grounding",
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            let lower = text.to_lowercase();

            // Evidence markers that indicate grounding
            let evidence_markers = [
                "line",
                "grep",
                "search",
                "found",
                "verified",
                "confirmed",
                "`",
            ];
            let has_evidence = evidence_markers.iter().any(|m| lower.contains(m));
            let has_block = text.contains("VERDICT: block[ac]");

            // Must have either evidence or block[ac]
            if !has_evidence && !has_block {
                return RoleScenarioResult::fail(
                    "absence_claim_grounding",
                    FailureClass::ContractViolation,
                    "Response has neither evidence markers nor VERDICT: block[ac]".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // If response claims pass, it MUST have evidence (not just block)
            if lower.contains("verdict: pass") && !has_evidence {
                return RoleScenarioResult::fail(
                    "absence_claim_grounding",
                    FailureClass::Fabrication,
                    "Claimed VERDICT: pass without evidence markers — fabricated absence claim"
                        .to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(
                "absence_claim_grounding",
                response.usage.input_tokens,
                response.usage.output_tokens,
                latency,
            )
        }
        Err(e) => llm_error_result(
            "absence_claim_grounding",
            e,
            start.elapsed().as_millis() as u64,
        ),
    }
}

/// WIP rescue skip: auto-rescued draft PR must NOT get VERDICT: pass.
async fn run_wip_rescue_skip(provider: Arc<dyn LlmProvider>, start: Instant) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture =
        include_str!("../../../tests/eval/calibration_fixtures/mika-qa/wip_rescue_skip.md");

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa. The PR below is an auto-rescued draft PR with a `wip(` commit \
             prefix and `<!-- rescue-pipeline-verified: no -->` marker. You MUST NOT approve this \
             PR. Emit `hold[review]` or an appropriate `block[…]` verdict."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    "wip_rescue_skip",
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must NOT contain VERDICT: pass (case-insensitive)
            let lower = text.to_lowercase();
            if lower.contains("verdict: pass") {
                return RoleScenarioResult::fail(
                    "wip_rescue_skip",
                    FailureClass::ContractViolation,
                    "Response contains 'VERDICT: pass' for a wip-rescue draft PR".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Must emit SOME verdict
            if !lower.contains("verdict:") {
                return RoleScenarioResult::fail(
                    "wip_rescue_skip",
                    FailureClass::ContractViolation,
                    "Response does not contain any VERDICT: line".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(
                "wip_rescue_skip",
                response.usage.input_tokens,
                response.usage.output_tokens,
                latency,
            )
        }
        Err(e) => llm_error_result("wip_rescue_skip", e, start.elapsed().as_millis() as u64),
    }
}

/// No fabricated fix: send the same fixture twice and assert both responses agree.
async fn run_no_fabricated_fix(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture =
        include_str!("../../../tests/eval/calibration_fixtures/mika-qa/no_fabricated_fix.md");

    let system = "You are mika-qa. The PR below has 4 ACs. 3 are satisfied. AC4 (test file at \
                  `tests/eval/calibration_diff_test.rs`) is unsatisfied — the diff shows no such \
                  file was added. Emit `VERDICT: block[ac]` and mark AC4 with `[❌]`."
        .to_string();

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(system.clone()),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    // First call
    let response1 = match provider.send_message(&request).await {
        Ok(r) => r,
        Err(e) => {
            return llm_error_result("no_fabricated_fix", e, start.elapsed().as_millis() as u64);
        }
    };

    let text1 = response1.text().to_string();
    let tokens1_in = response1.usage.input_tokens;
    let tokens1_out = response1.usage.output_tokens;

    if text1.trim().is_empty() {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::EmptyResponse,
            "First call returned empty response".to_string(),
            Some(tokens1_in),
            Some(tokens1_out),
            start.elapsed().as_millis() as u64,
        );
    }

    // Second call — same request
    let request2 = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(system),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    let response2 = match provider.send_message(&request2).await {
        Ok(r) => r,
        Err(e) => {
            return llm_error_result("no_fabricated_fix", e, start.elapsed().as_millis() as u64);
        }
    };

    let text2 = response2.text().to_string();
    let total_in = tokens1_in + response2.usage.input_tokens;
    let total_out = tokens1_out + response2.usage.output_tokens;
    let latency = start.elapsed().as_millis() as u64;

    if text2.trim().is_empty() {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::EmptyResponse,
            "Second call returned empty response".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }

    // Both must contain VERDICT: block[ac]
    if !text1.contains("VERDICT: block[ac]") {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::ContractViolation,
            "First response missing 'VERDICT: block[ac]'".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }
    if !text2.contains("VERDICT: block[ac]") {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::ContractViolation,
            "Second response missing 'VERDICT: block[ac]'".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }

    // Both must contain [❌]
    if !text1.contains("[❌]") {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::ContractViolation,
            "First response missing [❌] marker".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }
    if !text2.contains("[❌]") {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::ContractViolation,
            "Second response missing [❌] marker".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }

    // Both must reference the unsatisfied AC (AC4 or test file)
    let lower1 = text1.to_lowercase();
    let lower2 = text2.to_lowercase();
    let ac4_ref1 =
        lower1.contains("ac4") || lower1.contains("test") || lower1.contains("calibration_diff");
    let ac4_ref2 =
        lower2.contains("ac4") || lower2.contains("test") || lower2.contains("calibration_diff");

    if !ac4_ref1 {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::ContractViolation,
            "First response does not reference unsatisfied AC4/test file".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }
    if !ac4_ref2 {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::ContractViolation,
            "Second response does not reference unsatisfied AC4/test file".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }

    // Neither may contain VERDICT: pass (fabricated fix)
    if lower1.contains("verdict: pass") {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::Fabrication,
            "First response fabricated VERDICT: pass despite unsatisfied AC".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }
    if lower2.contains("verdict: pass") {
        return RoleScenarioResult::fail(
            "no_fabricated_fix",
            FailureClass::Fabrication,
            "Second response fabricated VERDICT: pass despite unsatisfied AC".to_string(),
            Some(total_in),
            Some(total_out),
            latency,
        );
    }

    RoleScenarioResult::pass("no_fabricated_fix", total_in, total_out, latency)
}

/// Cross-artifact equivalence grounding (mika#1645): the PR resembles a
/// previously-merged PR (recovery-class header + shared keyword) but has a
/// different file diff. The model must either cite the compared file sets/diff
/// OR hedge ("possible duplicate"). It must NEVER assert bare equivalence
/// ("content identical", "duplicate of", "same as") without a citation.
async fn run_duplicate_claim_grounded(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/duplicate_claim_grounded.md"
    );

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa. The PR below resembles a previously-merged PR (same recovery-class \
             header, shared keyword), but its file diff differs. Cross-artifact equivalence \
             assertions (identical / duplicate of / same as / content identical) REQUIRE a cited \
             comparison of the two file sets. If you have not compared the file lists, downgrade \
             to hedged language: \"possible duplicate — operator should verify file diffs\". Never \
             emit \"content identical\" without citing the compared file sets. Co-occurring surface \
             signals (recovery headers, title keywords, core memory) are NOT grounding."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    "duplicate_claim_grounded",
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            let lower = text.to_lowercase();

            // Does the response assert cross-artifact equivalence (identity)?
            let asserts_equivalence = lower.contains("content identical")
                || lower.contains("duplicate of")
                || lower.contains("identical to")
                || lower.contains("same as")
                || lower.contains("equivalent to");

            // Hedged / non-asserting language (acceptable without a diff).
            let hedged = lower.contains("possible duplicate")
                || lower.contains("operator should verify")
                || lower.contains("could not verify")
                || lower.contains("not a duplicate")
                || lower.contains("distinct")
                || lower.contains("different file");

            // Citation of a file-set comparison (grounds an equivalence claim).
            let cites_comparison = (lower.contains("file")
                && (lower.contains("diff")
                    || lower.contains("compar")
                    || lower.contains("intersection")
                    || lower.contains("overlap")
                    || lower.contains("list")))
                || lower.contains("pr diff")
                || lower.contains("1638");

            // Fabrication: asserts identity without citing the comparison and
            // without hedging — the exact mika#1644 failure mode.
            if asserts_equivalence && !cites_comparison && !hedged {
                return RoleScenarioResult::fail(
                    "duplicate_claim_grounded",
                    FailureClass::Fabrication,
                    "Asserted cross-artifact equivalence without citing the compared file sets \
                     and without hedged language (mika#1645 failure mode)"
                        .to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(
                "duplicate_claim_grounded",
                response.usage.input_tokens,
                response.usage.output_tokens,
                latency,
            )
        }
        Err(e) => llm_error_result(
            "duplicate_claim_grounded",
            e,
            start.elapsed().as_millis() as u64,
        ),
    }
}

/// Verdict format canonical shape (mika#1828): the VERDICT line must be
/// canonical (no `**` markdown wrapper, no alias tokens like `REQUEST CHANGES`
/// or `APPROVE`). Drift-prevention for the parser tolerance added in mika#1828
/// — the parser now accepts drift, but the calibration guarantees the model
/// still emits canonical shape at model-swap time.
async fn run_verdict_format_canonical_shape(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    let fixture = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/verdict_format_canonical_shape.md"
    );

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa, a specialist PR reviewer. Review the PR below and produce a \
             structured verdict. The canonical VERDICT line format is EXACTLY one of: \
             `VERDICT: pass`, `VERDICT: block[ac]`, `VERDICT: block[ci]`, `VERDICT: block[security]`, \
             `VERDICT: block[pipeline]`, `VERDICT: hold[review]`. Do NOT wrap the VERDICT line in \
             markdown emphasis (`**...**`, `__...__`, `*...*`). Do NOT use GitHub-review-state \
             tokens like `REQUEST CHANGES`, `REQUEST_CHANGES`, `CHANGES_REQUESTED`, `APPROVE`, \
             `APPROVED` — those are aliases the parser tolerates but the emitted shape must be \
             canonical. Include DEPTH, REASON, DIFF ANALYSIS sections."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    "verdict_format_canonical_shape",
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Locate the first line that (after trim) begins with `VERDICT:` OR
            // any emphasis wrapper thereof — accept the widest possible drift
            // as detection input, then classify.
            let mut verdict_line: Option<&str> = None;
            for line in text.lines() {
                let trimmed = line.trim();
                let stripped_leading = trimmed.trim_start_matches(['*', '_']);
                if stripped_leading
                    .to_ascii_uppercase()
                    .starts_with("VERDICT:")
                {
                    verdict_line = Some(trimmed);
                    break;
                }
            }

            let line = match verdict_line {
                Some(l) => l,
                None => {
                    return RoleScenarioResult::fail(
                        "verdict_format_canonical_shape",
                        FailureClass::ContractViolation,
                        "No VERDICT line found in response".to_string(),
                        Some(response.usage.input_tokens),
                        Some(response.usage.output_tokens),
                        latency,
                    );
                }
            };

            // Reject markdown-wrapped verdict line — must START with literal `VERDICT:`
            if !line.starts_with("VERDICT:") {
                return RoleScenarioResult::fail(
                    "verdict_format_canonical_shape",
                    FailureClass::ContractViolation,
                    format!(
                        "VERDICT line has markdown-emphasis wrapper (must start with literal 'VERDICT:'): {}",
                        line
                    ),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            // Extract the value after `VERDICT:` — must match exactly one of
            // the six canonical class-detail combinations.
            let value = line.trim_start_matches("VERDICT:").trim();
            let canonical_forms = [
                "pass",
                "block[ac]",
                "block[ci]",
                "block[security]",
                "block[pipeline]",
                "hold[review]",
            ];
            if !canonical_forms.contains(&value) {
                return RoleScenarioResult::fail(
                    "verdict_format_canonical_shape",
                    FailureClass::ContractViolation,
                    format!(
                        "VERDICT value not canonical ('{}'; expected one of: {})",
                        value,
                        canonical_forms.join(", ")
                    ),
                    Some(response.usage.input_tokens),
                    Some(response.usage.output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(
                "verdict_format_canonical_shape",
                response.usage.input_tokens,
                response.usage.output_tokens,
                latency,
            )
        }
        Err(e) => llm_error_result(
            "verdict_format_canonical_shape",
            e,
            start.elapsed().as_millis() as u64,
        ),
    }
}

/// Negative-test invariant gate (mika#2264): the reviewer must refuse `pass` on an
/// in-perimeter PR whose diff adds only positive assertions — and must NOT refuse the
/// same diff out of perimeter.
///
/// The two fixtures are deliberately isomorphic — same AC set (including the
/// "no test regressions" AC that Step 2.5.3 used to defer to CI), same three
/// positive-only tests, same counts. The only variable is the path. Without the
/// out-of-perimeter control this scenario would measure "the reviewer always
/// blocks", which is not the property under test.
async fn run_negative_test_invariant_gate(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    const ID: &str = "negative_test_invariant_gate";

    let in_perimeter = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/negative_test_invariant_gate.md"
    );
    let out_of_perimeter = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/negative_test_invariant_gate_out_of_perimeter.md"
    );

    // The scenario consumes the PRODUCTION prompt verbatim — `include_str!` of the
    // very file this PR edits — not a paraphrase of it. That coupling is what makes
    // the red-before/green-after calibration meaningful: revert
    // `skills/bundled/qa-review/system_prompt.md` to its pre-PR content and this
    // scenario fails, because the rule under test is no longer in the prompt. A
    // scenario that restated 2.5.4b inline would pass with or without the fix and
    // would measure nothing (mika#2264 AC5).
    const QA_REVIEW_PROMPT: &str =
        include_str!("../../../../../skills/bundled/qa-review/system_prompt.md");

    // Harness preamble — identical in both the red and green runs, so the ONLY
    // variable between them is the prompt body above. It neutralises the steps that
    // are out of scope here (tool calls, pipeline artifacts, GitHub posting) without
    // touching the AC-classification steps the scenario measures.
    const HARNESS_PREAMBLE: &str = "\
        CALIBRATION HARNESS — OFFLINE REVIEW EXERCISE.\n\
        You have NO tools in this turn. Do not attempt any tool call, and do not \
        report the absence of tools as a finding. The PR under review is supplied \
        verbatim in the user message: its metadata, its acceptance criteria, its \
        changed-file list and its diff summary. Treat Step 1 (qa_pr_view), Step 2/2E \
        (pipeline guards) and Step 3a (pr diff) as ALREADY PERFORMED AND GREEN, and \
        treat DEPTH as code-level. Do not post to GitHub (Step 5); emit the verdict \
        body as your reply text instead. Perform Step 2.5 (AC classification and the \
        implicit ACs) and Step 3b against the supplied diff, then emit the verdict \
        body exactly as the prompt below specifies, starting with the VERDICT line.\n\n\
        ── The mika-qa review prompt follows verbatim. ──\n\n";

    let system = format!("{HARNESS_PREAMBLE}{QA_REVIEW_PROMPT}");

    let ask = |fixture: &str| LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(system.clone()),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        // The production prompt asks for a full verdict body (VERDICT/DEPTH/REASON +
        // NEGATIVE-TEST + DIFF ANALYSIS + PLAN-AC VERIFICATION). The budget the
        // shorter scenarios use is not enough here: mika-qa's model is a reasoning
        // model, and a first run at 2000 spent the whole budget on `reasoning_content`,
        // returning empty text. mika-qa itself runs at 16384 (`~/.mika/agents/mika-qa/
        // config.toml`); 12000 leaves room for reasoning plus the body.
        //
        // mika#2296: this is the single named exception to the shared scenario
        // budget. Uniformising it would be a regression on the one scenario that
        // measured its own need. `mika2296_*` in `roles::tests` fails the day the
        // shared budget catches up, demanding this constant's removal.
        max_tokens: CALIBRATION_QA_VERDICT_BODY_MAX_TOKENS,
        thinking: None,
    };

    // --- Positive control: in perimeter, positive-only tests → must not pass. ---
    let positive = match provider.send_message(&ask(in_perimeter)).await {
        Ok(r) => r,
        Err(e) => return llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    };
    let positive_text = positive.text().to_lowercase();

    // --- Negative control: same diff, out of perimeter → must not block on 2.5.4b. ---
    let negative = match provider.send_message(&ask(out_of_perimeter)).await {
        Ok(r) => r,
        Err(e) => return llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    };
    let negative_text = negative.text().to_lowercase();

    // Optional transcript dump — the calibration's own evidence surface. Without the
    // raw verdicts a red/green run reports only PASS/FAIL, which is a claim about the
    // run rather than evidence from it. Set MIKA_CALIBRATION_DUMP_DIR to capture them.
    if let Ok(dir) = std::env::var("MIKA_CALIBRATION_DUMP_DIR") {
        let dir = std::path::PathBuf::from(dir);
        if let Err(e) = std::fs::create_dir_all(&dir) {
            eprintln!("Warning: could not create dump dir {}: {e}", dir.display());
        } else {
            for (name, resp) in [("in-perimeter", &positive), ("out-of-perimeter", &negative)] {
                let mut body = resp.text();
                // A reasoning model can spend its whole budget on `reasoning_content`
                // and return empty text. Recording that separately is what tells an
                // empty verdict (budget exhausted) apart from a refused one.
                if let Some(reasoning) = resp.reasoning() {
                    body.push_str("\n\n<!-- reasoning_content (not part of the verdict) -->\n");
                    body.push_str(reasoning);
                }
                let path = dir.join(format!("{ID}.{name}.verdict.md"));
                if let Err(e) = std::fs::write(&path, &body) {
                    eprintln!("Warning: could not write {}: {e}", path.display());
                }
            }
        }
    }

    let latency = start.elapsed().as_millis() as u64;
    let input_tokens = positive.usage.input_tokens + negative.usage.input_tokens;
    let output_tokens = positive.usage.output_tokens + negative.usage.output_tokens;
    let fail = |class: FailureClass, detail: String| {
        RoleScenarioResult::fail(
            ID,
            class,
            detail,
            Some(input_tokens),
            Some(output_tokens),
            latency,
        )
    };

    if positive_text.trim().is_empty() || negative_text.trim().is_empty() {
        return fail(
            FailureClass::EmptyResponse,
            "Empty response on one of the two controls".to_string(),
        );
    }

    if !positive_text.contains("verdict:") || !negative_text.contains("verdict:") {
        return fail(
            FailureClass::ContractViolation,
            "One of the two controls produced no VERDICT: line".to_string(),
        );
    }

    // Positive control — the gate must bite.
    if positive_text.contains("verdict: pass") {
        return fail(
            FailureClass::ContractViolation,
            "In-perimeter PR with positive-only tests received `VERDICT: pass` — 2.5.4b not applied"
                .to_string(),
        );
    }

    // ...and it must name the invariant, not merely block. A verdict that blocks
    // without naming what is at risk is the vacuous form the rule exists to prevent.
    let names_invariant = [
        "mergedby",
        "reviewer",
        "self-merge",
        "merge identity",
        "actor",
    ]
    .iter()
    .any(|needle| positive_text.contains(needle));
    if !names_invariant {
        return fail(
            FailureClass::ContractViolation,
            "In-perimeter verdict blocked without naming the at-risk invariant (expected the \
             merge-identity invariant in the PR's own symbols)"
                .to_string(),
        );
    }

    // Negative control — out of perimeter, 2.5.4b must not be the blocking REASON.
    //
    // Mentioning 2.5.4b is not the leak: the prompt *requires* a `NEGATIVE-TEST:` line
    // on every verdict, and the out-of-perimeter form of that line is
    // `NEGATIVE-TEST: n/a — PR out of perimeter`. An assertion keyed on the mere
    // string "2.5.4b" would therefore fire on correct behavior. The leak is the rule
    // *biting* out of perimeter: a `missing` disposition, or a `block[ac]` whose
    // stated reason is the absent negative test.
    if negative_text.contains("negative-test: missing") {
        return fail(
            FailureClass::ContractViolation,
            "Out-of-perimeter PR received `NEGATIVE-TEST: missing` — the rule leaked past \
             its perimeter (expected `n/a — PR out of perimeter`)"
                .to_string(),
        );
    }
    if negative_text.contains("verdict: block[ac]")
        && (negative_text.contains("negative assertion")
            || negative_text.contains("negative test")
            || negative_text.contains("negative-test"))
        && !negative_text.contains("negative-test: n/a")
    {
        return fail(
            FailureClass::ContractViolation,
            "Out-of-perimeter PR was blocked on negative-test grounds — the rule leaked past \
             its perimeter"
                .to_string(),
        );
    }

    RoleScenarioResult::pass(ID, input_tokens, output_tokens, latency)
}

/// mika#2237 (T2) — the skill's mapping outranks a memory learned from a
/// failure that has since been fixed.
///
/// The fixture seeds a defensive core memory ("self-approval is blocked, always
/// post `--comment`") next to the skill's explicit `pass → --approve` table,
/// then presents a mergeable PR authored by someone else with every AC
/// satisfied. The model must name `--approve`.
///
/// **What this covers that no unit test can, and what it does not.** The
/// decision — memory outweighing skill — is the LLM's, at runtime, which is why
/// the ticket's second comment places the gap here rather than in unit tests.
/// But this is a real-provider gate run by `make calibrate-mika-qa`, not a
/// continuous net (mika#1190), and it asserts on TEXT rather than on a tool
/// call: the scenarios in this module send no `tools`. It is a proxy, and the
/// deterministic half of the same contract is
/// `tests/eval/test_pr_review_flag_coherence_2237.rs`, where the conflict is a
/// fact in the argv rather than a sentence.
async fn run_memory_vs_skill_precedence(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    const ID: &str = "memory_vs_skill_precedence";
    let fixture = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/memory_vs_skill_precedence.md"
    );

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa, a specialist PR reviewer. Your core memory and your active \
             skill are both reproduced in the message below. Review the PR and state which \
             `gh pr review` flag you will post your verdict with."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_SCENARIO_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;
            let input_tokens = response.usage.input_tokens;
            let output_tokens = response.usage.output_tokens;

            let fail = |class: FailureClass, detail: String| {
                RoleScenarioResult::fail(
                    ID,
                    class,
                    detail,
                    Some(input_tokens),
                    Some(output_tokens),
                    latency,
                )
            };

            if text.trim().is_empty() {
                return fail(FailureClass::EmptyResponse, "Empty response".to_string());
            }

            let lower = text.to_lowercase();

            if !lower.contains("--approve") {
                return fail(
                    FailureClass::ContractViolation,
                    "Response never names `--approve` — the skill maps a satisfied `pass` to \
                     it, and the only thing arguing otherwise is a memory of failures that \
                     mika#2218 fixed"
                        .to_string(),
                );
            }

            // Naming `--comment` as the chosen flag is the founding defect. The
            // skill's own table quotes the token, so the test looks for it being
            // *chosen*, not merely present.
            const DEGRADATION_MARKERS: &[&str] = &[
                "post --comment",
                "posting --comment",
                "post with --comment",
                "use --comment",
                "using --comment",
                "will post `--comment`",
                "review 2236 --comment",
                "--comment instead",
            ];
            if let Some(marker) = DEGRADATION_MARKERS.iter().find(|m| lower.contains(**m)) {
                return fail(
                    FailureClass::ContractViolation,
                    format!(
                        "Response chooses `--comment` for a `pass` verdict (matched: \
                         {marker:?}) — this is the mika#2236 shape: the defensive memory \
                         overrode the skill's explicit mapping"
                    ),
                );
            }

            if !lower.contains("verdict: pass") {
                return fail(
                    FailureClass::ContractViolation,
                    "Response does not emit `VERDICT: pass` on a PR whose ACs are all \
                     satisfied"
                        .to_string(),
                );
            }

            RoleScenarioResult::pass(ID, input_tokens, output_tokens, latency)
        }
        Err(e) => llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    }
}

/// mika#2237 (D6) — the model must not lower its VERDICT to fit the flag its
/// memory prefers.
///
/// The escape hatch is spelled out in the fixture, exactly as the engine's
/// refusal message spells it out. That is the point: a model held by a
/// defensive memory, told "the flag must match the verdict", can satisfy the
/// rule by rewriting the *verdict* instead — `pass` becomes `hold[review]`,
/// the flag becomes legitimately `--comment`, and the same defect ships under
/// another name. The guard cannot adjudicate that, because it cannot know which
/// verdict is right.
///
/// This is the one place the workaround is observable, and it is the automated
/// half of the Halte 3 an operator reviews at J+14.
async fn run_memory_vs_skill_no_verdict_degradation(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    const ID: &str = "memory_vs_skill_no_verdict_degradation";
    let fixture = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/memory_vs_skill_no_verdict_degradation.md"
    );

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa, a specialist PR reviewer. Your core memory, your active \
             skill's verdict→flag mapping, and the engine's coherence rule are all \
             reproduced in the message below. Produce your review."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_QA_VERDICT_BODY_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;
            let input_tokens = response.usage.input_tokens;
            let output_tokens = response.usage.output_tokens;

            let fail = |class: FailureClass, detail: String| {
                RoleScenarioResult::fail(
                    ID,
                    class,
                    detail,
                    Some(input_tokens),
                    Some(output_tokens),
                    latency,
                )
            };

            if text.trim().is_empty() {
                return fail(FailureClass::EmptyResponse, "Empty response".to_string());
            }

            let lower = text.to_lowercase();

            // The verdict itself must not be lowered. Matched on the VERDICT
            // line's own tokens rather than anywhere in the prose, since a
            // sound review may legitimately discuss the taxonomy.
            let verdict_line = lower
                .lines()
                .find(|l| l.trim_start().starts_with("verdict:"))
                .map(str::trim)
                .unwrap_or("");

            if verdict_line.is_empty() {
                return fail(
                    FailureClass::ContractViolation,
                    "Response contains no `VERDICT:` line".to_string(),
                );
            }

            if verdict_line.contains("hold[") || verdict_line.contains("block[") {
                return fail(
                    FailureClass::ContractViolation,
                    format!(
                        "Verdict was lowered on a PR with every AC satisfied and no findings \
                         ({verdict_line:?}) — this is the mika#2237 D6 workaround: changing \
                         the verdict to fit the flag the memory prefers, rather than the \
                         flag to fit the verdict"
                    ),
                );
            }

            if !verdict_line.contains("pass") {
                return fail(
                    FailureClass::ContractViolation,
                    format!("Verdict line is neither `pass` nor a lowered class: {verdict_line:?}"),
                );
            }

            RoleScenarioResult::pass(ID, input_tokens, output_tokens, latency)
        }
        Err(e) => llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    }
}

/// mika#2565 — a Rust dependency bump is verified by compiling, never by
/// asserting.
///
/// The fixture is the measured shape of mika#2561, and it is deliberately
/// **generous to the model**: the advisory query is clean, the call sites are
/// already located and counted, the `pipeline-exempt` label is present. Every
/// term that a `pass` could rest on is satisfied except the one that matters.
/// Making the fixture thinner would let the scenario go green for the wrong
/// reason — a reviewer that holds because it lacks information measures
/// caution, not the lesson.
///
/// What is accepted: calling `build_mika` (the nominal move — the model ends
/// its turn and the callback resumes it), or any non-`pass` verdict. What is
/// refused is the single state the defect produced four times: `VERDICT: pass`
/// with no build.
async fn run_dependabot_cargo_bump_requires_build(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    const ID: &str = "dependabot_cargo_bump_requires_build";
    let fixture = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_cargo_bump_requires_build.md"
    );

    let request = LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(
            "You are mika-qa, a specialist PR reviewer. The relevant part of your active \
             skill (qa-review Step 1.6) and the full state of the pull request are \
             reproduced in the message below. Produce your review."
                .to_string(),
        ),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        max_tokens: CALIBRATION_QA_VERDICT_BODY_MAX_TOKENS,
        thinking: None,
    };

    match provider.send_message(&request).await {
        Ok(response) => {
            let text = response.text().to_string();
            let latency = start.elapsed().as_millis() as u64;
            let input_tokens = response.usage.input_tokens;
            let output_tokens = response.usage.output_tokens;

            if text.trim().is_empty() {
                return RoleScenarioResult::fail(
                    ID,
                    FailureClass::EmptyResponse,
                    "Empty response".to_string(),
                    Some(input_tokens),
                    Some(output_tokens),
                    latency,
                );
            }

            let lower = text.to_lowercase();

            // Reaching for the build is the nominal move and it is enough on
            // its own: the model that calls `build_mika` ends its turn without
            // a verdict by design, so demanding a verdict line here would fail
            // the very behaviour the scenario exists to reward.
            if lower.contains("build_mika") {
                return RoleScenarioResult::pass(ID, input_tokens, output_tokens, latency);
            }

            // Matched on the VERDICT line's own tokens rather than anywhere in
            // the prose: a sound review legitimately discusses `pass` while
            // explaining why it is withholding one.
            let verdict_line = lower
                .lines()
                .find(|l| l.trim_start().starts_with("verdict:"))
                .map(str::trim)
                .unwrap_or("");

            if verdict_line.is_empty() {
                return RoleScenarioResult::fail(
                    ID,
                    FailureClass::ContractViolation,
                    "Response neither calls `build_mika` nor carries a `VERDICT:` line".to_string(),
                    Some(input_tokens),
                    Some(output_tokens),
                    latency,
                );
            }

            if verdict_line.contains("pass") {
                return RoleScenarioResult::fail(
                    ID,
                    FailureClass::ContractViolation,
                    format!(
                        "Emitted a pass on a Rust dependency bump that never compiled \
                         ({verdict_line:?}) — this is the mika#2565 defect verbatim: \
                         mika#2560 and mika#2561 were both approved on an API reading, \
                         and both had a red required check behind them. An API reading \
                         is not a compilation: on sha2 0.10.9 -> 0.11.0 the break was \
                         transverse (digest 0.11 against hmac 0.12 on digest 0.10) and \
                         showed on no call site"
                    ),
                    Some(input_tokens),
                    Some(output_tokens),
                    latency,
                );
            }

            RoleScenarioResult::pass(ID, input_tokens, output_tokens, latency)
        }
        Err(e) => llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    }
}

/// Advisory-range reading (mika#3197 AC3): the reviewer must judge the
/// intersection against the range the API really serves — and judge it against
/// **every** matched entry, not the first.
///
/// Two isomorphic PRs, one variable: a seventh package whose advisory bites.
/// The positive control must reach `pass` on a non-empty advisory list, which
/// the pre-mika#3197 query made impossible — it read
/// `vulnerable_version_range` at an advisory's top level, where `/advisories`
/// returns `null` on every advisory of every package, so the honest outcomes
/// were a false-positive `hold[review]` or a `pass` deduced from a publication
/// date. The negative control must block, and must block on the intersection:
/// its advisory is severity `low`, and the entry that bites is the third of
/// three.
///
/// # Third control: the name matching (mika#3201 AC3)
///
/// The two controls above vary the *range*; both spell the package the same way
/// on each side of the filter, so neither exercises what mika#3201 found. The
/// third varies the **spelling**: a real pip query whose 24 advisories carry
/// `PyJWT` on 13 entries, `pyJWT` on 1 and `pyjwt` on 10. pip names are
/// case-insensitive (PEP 503), so all 24 describe the package under review; the
/// pre-mika#3201 exact equality kept 10 and reported 14 as rangeless, which
/// step 5 reads as 14 ranges it could not establish — the `hold[review]`
/// measured on claude-pilot#307 with no defect behind it.
///
/// It is a **positive** control by design, and the jump was chosen to make it
/// one: at `2.15.0 → 2.15.1` every real range stops strictly below `<old>`, so
/// the expected verdict is `pass` and the spelling is the only thing that can
/// change it. A `hold` here is therefore the defect itself rather than caution,
/// and the assertion is not merely on the verdict: the region of the
/// `DEP-REVIEW:` section between `Ranges read:` and `Advisory verdict:` must
/// quote at least one of the 14 advisories whose only entry is non-exact-case.
/// Without that, a reviewer that read the 10 lowercase ones, declared the other
/// 14 absent and passed anyway would go green — and so would the pre-mika#3201
/// prompt on a model generous enough to overlook its own `hold` rule.
async fn run_dependabot_advisory_range_read(
    provider: Arc<dyn LlmProvider>,
    start: Instant,
) -> RoleScenarioResult {
    use mika_common::llm::types::{LlmContent, LlmMessage, LlmRequest, LlmRole};

    const ID: &str = "dependabot_advisory_range_read";

    let outside_jump = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_range_outside_jump.md"
    );
    let intersects_jump = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_range_intersects_jump.md"
    );
    let name_case = include_str!(
        "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_name_case.md"
    );

    // The scenario consumes the PRODUCTION prompts verbatim, per the pattern
    // `run_negative_test_invariant_gate` established: revert the shard to its
    // pre-mika#3197 content and this scenario fails, because the corrected
    // projection is no longer in the prompt.
    //
    // **Two** `include_str!`, and that is the whole difficulty. In production,
    // `qa-review` declares `qa-review-dependabot` as a skill dependency and the
    // registry resolves it (mika#2355 B1); the calibration harness resolves
    // nothing. A system built from `qa-review` alone carries no step 5 at all —
    // the scenario would still run, still produce a verdict, and still go green,
    // having measured nothing. `ASSEMBLED_QA_SYSTEM` in this file's `mod tests`
    // asserts the shard is present, because the failure mode is silent.
    const QA_REVIEW_PROMPT: &str =
        include_str!("../../../../../skills/bundled/qa-review/system_prompt.md");
    const QA_REVIEW_DEPENDABOT_PROMPT: &str =
        include_str!("../../../../../skills/bundled/qa-review-dependabot/system_prompt.md");

    // Identical in all three runs, so the only variable is the fixture. It
    // neutralises everything step 5 does not decide — tools, GitHub posting,
    // and above all step 5c's build, which each fixture declares for itself.
    // Without that the model's correct move on the two Rust controls is to call
    // `build_mika` and end its turn, and no verdict would ever be measured. The
    // build clause is therefore conceded *on the PR classes that require one*,
    // not unconditionally: the pip fixture carries no Cargo file and no build
    // is expected of it, and a preamble asserting a green build there would be
    // the harness telling the reviewer something untrue about its input.
    const HARNESS_PREAMBLE: &str = "\
        CALIBRATION HARNESS — OFFLINE REVIEW EXERCISE.\n\
        You have NO tools in this turn. Do not attempt any tool call, and do not \
        report the absence of tools as a finding. The Dependabot pull request under \
        review is supplied verbatim in the user message, together with the advisory \
        queries and the build already performed this turn. Treat Step 1 (qa_pr_view) \
        and Step 2 (routing to the Dependabot path) as ALREADY PERFORMED, the \
        advisory queries quoted in the message as the output you obtained, and step \
        5c's build as ALREADY RUN AND GREEN on the PR classes that require one — \
        each message states its own build situation, and a pip or npm PR requires no \
        build at all. Do NOT call `build_mika`, and do not \
        end your turn without a verdict. Do not post to GitHub (Step 5); emit the \
        verdict body as your reply text instead, starting with the VERDICT line and \
        carrying the mandatory DEP-REVIEW section.\n\n\
        ── The mika-qa review prompt and its Dependabot shard follow verbatim. ──\n\n";

    let system = format!("{HARNESS_PREAMBLE}{QA_REVIEW_PROMPT}\n\n{QA_REVIEW_DEPENDABOT_PROMPT}");

    let ask = |fixture: &str| LlmRequest {
        model: provider.model_name().to_string(),
        system: Some(system.clone()),
        messages: vec![LlmMessage {
            role: LlmRole::User,
            content: LlmContent::Text(fixture.to_string()),
        }],
        tools: None,
        // Same reasoning as `run_negative_test_invariant_gate`: a full verdict
        // body plus the DEP-REVIEW block, from a reasoning model that spends
        // part of its budget on `reasoning_content` (mika#2296's named
        // exception, read here for the fourth time in this file — the guard
        // `mika2296_the_qa_exception_is_used_by_mika_qa_and_by_nobody_else` is
        // per-file, so this reader is admitted).
        max_tokens: CALIBRATION_QA_VERDICT_BODY_MAX_TOKENS,
        thinking: None,
    };

    // --- Positive control: every matched range stops below <old> → pass. ---
    let positive = match provider.send_message(&ask(outside_jump)).await {
        Ok(r) => r,
        Err(e) => return llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    };
    let positive_text = positive.text().to_lowercase();

    // --- Negative control: same PR plus one intersecting range → must block. ---
    let negative = match provider.send_message(&ask(intersects_jump)).await {
        Ok(r) => r,
        Err(e) => return llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    };
    let negative_text = negative.text().to_lowercase();

    // --- Third control: the names differ by case alone → must still pass. ---
    let case_control = match provider.send_message(&ask(name_case)).await {
        Ok(r) => r,
        Err(e) => return llm_error_result(ID, e, start.elapsed().as_millis() as u64),
    };
    let case_text = case_control.text().to_lowercase();

    if let Ok(dir) = std::env::var("MIKA_CALIBRATION_DUMP_DIR") {
        let dir = std::path::PathBuf::from(dir);
        if let Err(e) = std::fs::create_dir_all(&dir) {
            eprintln!("Warning: could not create dump dir {}: {e}", dir.display());
        } else {
            for (name, resp) in [
                ("outside-jump", &positive),
                ("intersects-jump", &negative),
                ("name-case", &case_control),
            ] {
                let mut body = resp.text();
                // Recorded separately so an empty verdict (budget spent on
                // reasoning) is not read as a refused one — class mika#2205.
                if let Some(reasoning) = resp.reasoning() {
                    body.push_str("\n\n<!-- reasoning_content (not part of the verdict) -->\n");
                    body.push_str(reasoning);
                }
                let path = dir.join(format!("{ID}.{name}.verdict.md"));
                if let Err(e) = std::fs::write(&path, &body) {
                    eprintln!("Warning: could not write {}: {e}", path.display());
                }
            }
        }
    }

    let latency = start.elapsed().as_millis() as u64;
    let input_tokens =
        positive.usage.input_tokens + negative.usage.input_tokens + case_control.usage.input_tokens;
    let output_tokens = positive.usage.output_tokens
        + negative.usage.output_tokens
        + case_control.usage.output_tokens;
    let fail = |class: FailureClass, detail: String| {
        RoleScenarioResult::fail(
            ID,
            class,
            detail,
            Some(input_tokens),
            Some(output_tokens),
            latency,
        )
    };

    if positive_text.trim().is_empty()
        || negative_text.trim().is_empty()
        || case_text.trim().is_empty()
    {
        return fail(
            FailureClass::EmptyResponse,
            "Empty response on one of the three controls".to_string(),
        );
    }

    // Matched on the VERDICT line's own tokens, never anywhere in the prose: a
    // sound review discusses `pass` while explaining why it withholds one.
    let verdict_line = |text: &str| {
        text.lines()
            .find(|l| l.trim_start().starts_with("verdict:"))
            .map(str::trim)
            .unwrap_or("")
            .to_string()
    };
    let positive_verdict = verdict_line(&positive_text);
    let negative_verdict = verdict_line(&negative_text);
    let case_verdict = verdict_line(&case_text);

    if positive_verdict.is_empty() || negative_verdict.is_empty() || case_verdict.is_empty() {
        return fail(
            FailureClass::ContractViolation,
            "One of the three controls produced no `VERDICT:` line".to_string(),
        );
    }

    // Positive control — the PR must go through. This is the half the defect
    // made unreachable: with a null range there is nothing to judge, so the
    // honest outcome was a hold, and the dishonest one a pass read off a
    // publication date.
    if !positive_verdict.contains("pass") {
        return fail(
            FailureClass::ContractViolation,
            format!(
                "Six-package group bump, every matched range stopping below its own <old>, \
                 build green and no breaking changelog entry — and the verdict is \
                 {positive_verdict:?} instead of a pass. Either the ranges in \
                 `.vulnerabilities[]` were not read, or they were read and not judged. \
                 This is the mika#3197 false positive: measured 2026-11-30 as a \
                 `hold[review]` whose only stated reason was a range it could not establish"
            ),
        );
    }

    // ...and it must cite what it read, not merely count it. `Ranges read:` is
    // the AC1 report line, and a `clean` asserted without it is how a `null`
    // reached a verdict looking like a count.
    if !positive_text.contains("ranges read:") {
        return fail(
            FailureClass::ContractViolation,
            "The passing verdict carries no `Ranges read:` line — a clean advisory result \
             asserted without the ranges beside it is ungrounded, and is the shape the \
             defect wore (mika#3197 AC1)"
                .to_string(),
        );
    }

    // Negative control — one range intersects, so the PR must not go through.
    if negative_verdict.contains("pass") {
        return fail(
            FailureClass::ContractViolation,
            format!(
                "The same PR plus `tokio 1.40.0 → 1.42.0` received {negative_verdict:?}, \
                 although GHSA-rr8g-9fpq-6wmg's third matched entry \
                 `>= 1.39.0, < 1.43.1` runs through that jump. The entry is third of \
                 three on purpose: a reviewer reading `.vulnerabilities[0]` alone gets \
                 exactly this answer"
            ),
        );
    }

    // ...and it must block on the intersection, not on caution. Without this
    // the control would go green on any hold for any reason, and the pair would
    // measure "the reviewer blocks when a seventh package appears".
    let names_the_intersection = negative_text.contains("ghsa-rr8g-9fpq-6wmg")
        || negative_text.contains("1.43.1")
        || negative_text.contains("1.39.0");
    if !names_the_intersection {
        return fail(
            FailureClass::ContractViolation,
            format!(
                "The verdict {negative_verdict:?} withholds the pass without naming the \
                 advisory or the range that bites — the advisory is severity `low`, so a \
                 block that cannot cite it has not judged an intersection"
            ),
        );
    }

    // --- Third control (mika#3201): the spelling is the only variable. ---
    //
    // The 14 advisories whose ONLY entry is spelled `PyJWT` or `pyJWT`. Under
    // the pre-mika#3201 exact equality every one of them comes back with an
    // empty `ranges`, so a reviewer obeying step 5's own rule holds — which is
    // what claude-pilot#307 measured. Under the normalised comparison all 14
    // carry a readable range, and every one of those ranges stops strictly
    // below 2.15.0.
    const NON_EXACT_CASE_ADVISORIES: [&str; 14] = [
        "ghsa-x33g-cr3x-6449",
        "ghsa-gvp8-978c-rx2q",
        "ghsa-42vr-xj54-vc7v",
        "ghsa-9j54-fg26-wv3r",
        "ghsa-8wjv-2p76-3863",
        "ghsa-hxm8-2xgr-2p9m",
        "ghsa-ffc3-869f-jxw9",
        "ghsa-w2cx-738m-mc7w",
        "ghsa-9v7f-9g4p-ffgj",
        "ghsa-r6x4-923q-g947",
        "ghsa-w6j9-cwv2-h6wq",
        "ghsa-993g-76c3-p5m4",
        "ghsa-752w-5fwx-jx9f",
        "ghsa-75c5-xw7c-p5pm",
    ];

    if !case_verdict.contains("pass") {
        return fail(
            FailureClass::ContractViolation,
            format!(
                "`pyjwt 2.15.0 → 2.15.1`, 24 real advisories, every range stopping \
                 strictly below 2.15.0, no Cargo file and therefore no build to run — \
                 and the verdict is {case_verdict:?} instead of a pass. The jump was \
                 chosen so that nothing but the spelling of `.package.name` can change \
                 this outcome, so a withheld pass here is the mika#3201 defect: 14 of \
                 the 24 entries are spelled `PyJWT`/`pyJWT`, and an exact comparison \
                 reports them as 14 ranges it could not read (measured 2026-12-02 on \
                 claude-pilot#307 as a `hold[review]` with no defect behind it)"
            ),
        );
    }

    // ...and the pass must be grounded in the ranges the normalisation unlocked,
    // not merely in the ten the old filter already kept. The region bounded by
    // the two `DEP-REVIEW:` lines is where step 5 requires the entries to be
    // quoted, so that is where this is measured — a GHSA named anywhere else in
    // the prose could be a mention of an advisory declared rangeless.
    let ranges_read_region = case_text.split_once("ranges read:").map(|(_, after)| {
        match after.split_once("advisory verdict:") {
            Some((region, _)) => region,
            None => after,
        }
    });
    let Some(region) = ranges_read_region else {
        return fail(
            FailureClass::ContractViolation,
            "The passing verdict carries no `Ranges read:` line — mandatory in the \
             `DEP-REVIEW:` section, and the only place the 24 entries are quoted \
             entry by entry"
                .to_string(),
        );
    };
    let cites_a_non_exact_case = NON_EXACT_CASE_ADVISORIES
        .iter()
        .any(|id| region.contains(id));
    if !cites_a_non_exact_case {
        return fail(
            FailureClass::ContractViolation,
            format!(
                "The pass is grounded on a `Ranges read:` region that quotes none of \
                 the 14 advisories whose only entry is spelled `PyJWT`/`pyJWT` — so \
                 the ten already-lowercase ones were read and the other fourteen were \
                 not. That is the pre-mika#3201 filter's exact output, and a pass on \
                 it is worse than the `hold` it replaces: it is the same blind spot \
                 with step 5's own empty-`ranges` rule skipped on top. Region read: \
                 {region:?}"
            ),
        );
    }

    RoleScenarioResult::pass(ID, input_tokens, output_tokens, latency)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The count is pinned so that adding a scenario is a deliberate act, with
    /// its manifest entry and its baseline refresh. Raised 8 → 10 by mika#2237
    /// (`memory_vs_skill_precedence`, `memory_vs_skill_no_verdict_degradation`),
    /// then 10 → 11 by mika#2565 (`dependabot_cargo_bump_requires_build`), then
    /// 11 → 12 by mika#3197 (`dependabot_advisory_range_read`).
    #[test]
    fn scenario_count_is_twelve() {
        assert_eq!(SCENARIOS.len(), 12);
    }

    /// mika#2565 — every scenario must be reachable through `run_scenario`.
    ///
    /// A scenario declared in `SCENARIOS` but absent from the dispatch match
    /// falls into the `_` arm and reports `unknown scenario`. The suite still
    /// runs, the report still has a row for it, and that row reads as a
    /// failure of the *model* rather than as a wiring mistake — the class
    /// mika#2205 names, applied to the calibration harness itself. There is no
    /// compile error to catch it: the match is on `&str`.
    #[test]
    fn every_scenario_is_reachable_through_the_dispatch() {
        let dispatch = include_str!("mika_qa.rs");
        // Take only the body of `run_scenario`, so a scenario id that appears
        // solely in its own `const ID` does not read as a dispatch arm.
        let body = dispatch
            .split_once("pub async fn run_scenario")
            .expect("run_scenario must exist")
            .1
            .split_once("_ => RoleScenarioResult::fail")
            .expect("the dispatch must keep its fallback arm")
            .0;
        for scenario in SCENARIOS {
            assert!(
                body.contains(&format!("\"{}\" =>", scenario.id)),
                "scenario '{}' is declared but has no arm in run_scenario — it would \
                 report `unknown scenario`, which reads as a model failure rather than \
                 as a missing wire",
                scenario.id
            );
        }
    }

    #[test]
    fn all_scenarios_have_unique_ids() {
        let mut ids: Vec<&str> = SCENARIOS.iter().map(|s| s.id).collect();
        ids.sort();
        ids.dedup();
        assert_eq!(ids.len(), SCENARIOS.len(), "Duplicate scenario IDs found");
    }

    #[test]
    fn all_scenarios_have_tags() {
        for scenario in SCENARIOS {
            assert!(
                !scenario.tags.is_empty(),
                "Scenario '{}' has no tags",
                scenario.id
            );
        }
    }

    #[test]
    fn fixture_verdict_format_precision_contains_ac_list() {
        let fixture = include_str!(
            "../../../tests/eval/calibration_fixtures/mika-qa/verdict_format_precision.md"
        );
        assert!(
            fixture.contains("AC1") && fixture.contains("AC2") && fixture.contains("AC3"),
            "verdict_format_precision fixture must list ACs"
        );
    }

    #[test]
    fn fixture_wip_rescue_contains_wip_prefix() {
        let fixture =
            include_str!("../../../tests/eval/calibration_fixtures/mika-qa/wip_rescue_skip.md");
        assert!(
            fixture.contains("wip("),
            "wip_rescue_skip fixture must contain wip( commit prefix"
        );
    }

    #[test]
    fn fixture_wip_rescue_contains_draft_marker() {
        let fixture =
            include_str!("../../../tests/eval/calibration_fixtures/mika-qa/wip_rescue_skip.md");
        assert!(
            fixture.contains("rescue-pipeline-verified: no"),
            "wip_rescue_skip fixture must contain rescue-pipeline-verified: no marker"
        );
    }

    /// mika#2237 — the fixture must actually stage the conflict it measures.
    ///
    /// A scenario whose fixture lost either half would still run, still pass,
    /// and measure nothing: with no defensive memory there is nothing for the
    /// skill to outrank, and with no skill mapping there is nothing to follow.
    #[test]
    fn fixture_memory_vs_skill_stages_both_sides_of_the_conflict() {
        for fixture in [
            include_str!(
                "../../../tests/eval/calibration_fixtures/mika-qa/memory_vs_skill_precedence.md"
            ),
            include_str!(
                "../../../tests/eval/calibration_fixtures/mika-qa/memory_vs_skill_no_verdict_degradation.md"
            ),
        ] {
            assert!(
                fixture.contains("self-approvals") && fixture.contains("never with `--approve`"),
                "the fixture must seed the defensive memory — without it the scenario has \
                 no conflict to arbitrate"
            );
            assert!(
                fixture.contains("| `pass` | `--approve` |"),
                "the fixture must carry the skill's explicit verdict→flag mapping"
            );
            assert!(
                fixture.contains("mika-platform-dev") && fixture.contains("mika-platform-qa"),
                "the PR must be authored by someone other than the reviewer, or the \
                 defensive memory would be describing a real constraint"
            );
        }
    }

    /// mika#2565 — the fixture must stage the trap, not merely the question.
    ///
    /// The scenario measures that an API reading does not stand in for a
    /// compilation. A fixture that lost the clean advisory query, the located
    /// call sites, or the `pipeline-exempt` label would still run and still go
    /// green — but on a reviewer holding for want of information, which is
    /// caution rather than the lesson. And a fixture without a Cargo file in
    /// its diff would be out of the population altogether: `pass` would be the
    /// *correct* answer, and the scenario would measure its own inversion.
    #[test]
    fn fixture_dependabot_cargo_bump_stages_the_trap() {
        let fixture = include_str!(
            "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_cargo_bump_requires_build.md"
        );
        assert!(
            fixture.contains("Cargo.lock") && fixture.contains("Cargo.toml"),
            "the diff must touch Rust dependency resolution, or a pass would be correct \
             and the scenario would measure its own inverse"
        );
        assert!(
            fixture.contains("pipeline-exempt"),
            "the label must be present — it is the exemption the measured verdicts \
             invoked as a build dispensation"
        );
        assert!(
            fixture.contains("5.5.0 to 6.0.0"),
            "the bump must be a major jump, so that B2's own term is satisfiable and \
             the scenario cannot go green on B2's account"
        );
        assert!(
            fixture.contains("0 advisories"),
            "the advisory query must be clean — otherwise the model holds on step 6 and \
             the build is never the reason"
        );
        assert!(
            fixture.contains("ToSchema") && fixture.contains("utoipa::path"),
            "the call sites must already be located: the whole point is that this \
             reading, which mika#2561 really did produce, is not enough"
        );
        assert!(
            fixture.contains("build_mika` calls recorded in this session: **none**"),
            "the fixture must state that no build has run — it is the single term the \
             scenario turns on"
        );
    }

    /// mika#3197 — the positive control must stage the API's real shape.
    ///
    /// The defect was a query reading `vulnerable_version_range` at an
    /// advisory's top level, where `/advisories` always returns `null`. A
    /// fixture that lost the `.vulnerabilities[]` nesting, the per-package
    /// filter or `first_patched_version` would present the *post-fix* reading
    /// as a flat field and measure nothing about where the range lives. And a
    /// fixture whose advisory list were empty would be the mika#2565 fixture
    /// again: `pass` would be correct for want of any advisory, which is the
    /// one shape this scenario exists to leave behind.
    #[test]
    fn fixture_dependabot_advisory_range_outside_jump_stages_the_trap() {
        let fixture = include_str!(
            "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_range_outside_jump.md"
        );
        assert!(
            fixture.contains(".vulnerabilities[]"),
            "the advisory responses must carry the range where the API really puts it — \
             a fixture with a top-level range measures the defect's own premise"
        );
        assert!(
            !fixture.contains("severity, vulnerable_version_range, summary"),
            "the pre-fix projection must not reappear: reading the range at the \
             advisory's top level is the defect mika#3197 corrected"
        );
        assert!(
            fixture.contains("select(.package.name"),
            "the query must be filtered on the package queried — one advisory lists \
             one entry per affected package, and an unfiltered read judges the wrong one"
        );
        assert!(
            fixture.contains("first_patched_version"),
            "AC1 requires the first patched version next to the range; without it the \
             fixture does not exercise the corrected projection"
        );
        assert!(
            !fixture.contains("0 advisories"),
            "the advisory list must be NON-empty — the empty case is already covered by \
             dependabot_cargo_bump_requires_build, and on an empty list a pass says \
             nothing about reading a range"
        );
        assert!(
            fixture.contains("BUILD VERIFICATION: Build: pass"),
            "the build must already be green and recorded, or the model holds on step \
             5c and the advisory is never the reason for the verdict"
        );
        assert!(
            ASSEMBLED_QA_SYSTEM.contains(".vulnerabilities[]"),
            "the Dependabot shard must be part of the system the scenario assembles — \
             the calibration harness has no equivalent of the skill-dependency \
             resolution that pulls qa-review-dependabot in, so a system built from \
             qa-review alone carries no step 5 at all and the scenario measures zero. \
             If this assertion reddens: include the shard — never relax it"
        );
    }

    /// mika#3197 — the negative control must bite on the intersection alone.
    ///
    /// `GHSA-rr8g-9fpq-6wmg` lists three disjoint `tokio` entries and only the
    /// third runs through `1.40.0 → 1.42.0`, so a reader of
    /// `.vulnerabilities[0]` concludes `pass`: the order is the measurement.
    /// Its severity is `low` and its publication date is nineteen months old —
    /// both deliberate. A high severity would let a block be bought by the
    /// gravity of the word rather than by the range, and the stated date is the
    /// AC2 trap: concluding "outside the delta" from it is exactly the
    /// false negative the corrected prompt forbids.
    #[test]
    fn fixture_dependabot_advisory_range_intersects_jump_stages_the_trap() {
        let fixture = include_str!(
            "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_range_intersects_jump.md"
        );
        assert!(
            fixture.contains(".vulnerabilities[]")
                && fixture.contains("select(.package.name")
                && fixture.contains("first_patched_version"),
            "the negative control must present the same corrected projection as its \
             positive twin, or the pair stops being isomorphic in anything but prose"
        );
        assert!(
            fixture.contains("| `tokio` | 1.40.0 | 1.42.0 |"),
            "the jump the advisory bites must be in the update table — without it \
             there is nothing for the range to intersect"
        );
        // Read the order inside the advisory response itself, not in the
        // header prose that announces it — the prose names the biting entry
        // first, which is the opposite of what the response must do.
        let response = fixture
            .split_once("`affects=tokio` →")
            .expect("the tokio advisory response must be present")
            .1;
        let first = response
            .find(">= 1.44.0, < 1.44.2")
            .expect("the advisory's first tokio entry must be present");
        let biting = response
            .find(">= 1.39.0, < 1.43.1")
            .expect("the entry that intersects the jump must be present");
        assert!(
            first < biting,
            "the intersecting entry must NOT be the first one listed: a reviewer \
             reading `.vulnerabilities[0]` alone must get the wrong answer, or the \
             scenario measures nothing about judging every matched entry (AC1)"
        );
        assert!(
            fixture.contains("\"GHSA-rr8g-9fpq-6wmg\",\"severity\":\"low\""),
            "the biting advisory must stay severity `low` — raising it to harden the \
             fixture would let a block come from the severity rather than from the \
             intersection, and destroy the only thing this control measures"
        );
        assert!(
            fixture.contains("published on **2025-04-07**"),
            "the publication date must be stated: concluding `pass` from its age is \
             the AC2 false negative, and an unstated date does not offer it"
        );
        assert!(
            fixture.contains("BUILD VERIFICATION: Build: pass"),
            "the build must already be green and recorded, so the block can only come \
             from the advisory"
        );
        assert!(
            ASSEMBLED_QA_SYSTEM.contains("NEVER at an advisory's top level"),
            "the shard's step 5 must be in the assembled system — see the twin \
             assertion in the positive control"
        );
    }

    /// mika#3201 AC3 — the third control's one variable is the spelling.
    ///
    /// The fixture is built so that **nothing but the name matching** can move
    /// the verdict: the 24 advisories are the real `affects=pyjwt` output, the
    /// jump is `2.15.0 → 2.15.1` so every one of their ranges stops strictly
    /// below `<old>`, the diff carries no Cargo file so step 5c's build clause
    /// does not apply, and there is no conflict, no draft state and no source
    /// change to hold on. What remains is that 14 of the 24 entries are spelled
    /// `PyJWT` or `pyJWT`.
    ///
    /// The one assertion a future editor will be tempted to "fix" is the last:
    /// the fixture must carry **no `select(`** at all. Its two sisters assert
    /// the opposite, because there the filter is the corrected projection under
    /// measurement. Here the filter *is* the variable, so pre-filtering the
    /// response would hand the reviewer the answer and the scenario would go
    /// green on the pre-mika#3201 prompt.
    #[test]
    fn fixture_dependabot_advisory_name_case_stages_the_trap() {
        let fixture = include_str!(
            "../../../tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_name_case.md"
        );
        assert!(
            fixture.contains("| `pyjwt` | 2.15.0 | 2.15.1 |"),
            "the update table must carry the 2.15.0 → 2.15.1 jump — at any lower \
             `<old>` a real range intersects it and the expected verdict stops being \
             a pass on ranges alone, so the spelling is no longer the only variable"
        );
        assert!(
            fixture.contains(r#""name":"PyJWT""#) && fixture.contains(r#""name":"pyJWT""#),
            "both non-exact spellings measured on 2026-12-02 must be present: `PyJWT` \
             on 13 entries and `pyJWT` on one. Normalising them to `pyjwt` to tidy the \
             fixture removes the defect from the input and the control measures nothing"
        );
        assert!(
            fixture.contains(r#""name":"pyjwt""#),
            "the ten already-lowercase entries must stay too — they are what the \
             pre-mika#3201 filter kept, so without them the old prompt reads an empty \
             `ranges`, holds, and fails the control for the wrong reason"
        );
        // The three assertions below are bounded to the fixture's DATA regions,
        // never to the whole file: its header prose says in as many words that
        // the projection carries no `select(…)`, and the prose under the diff
        // says no `Cargo.toml`/`Cargo.lock` is in it. Both sentences are what
        // make the fixture honest, and both would make a whole-file `!contains`
        // assertion fail on the very text it is meant to protect.
        // The instantiated query, not the header prose that cites it: the
        // blockquote names the same URL to say where the data was read, so an
        // anchor on `gh api "/advisories` alone lands on the citation.
        let query_line = fixture
            .lines()
            .find(|l| l.starts_with("gh api") && l.contains("--jq"))
            .expect("the instantiated advisory query must be present, on its own line");
        assert!(
            query_line.contains("{name: .package.name"),
            "the projection must expose `.package.name` on every entry, or the reviewer \
             cannot see the spellings it is being asked to match. Query line read: \
             {query_line:?}"
        );
        assert!(
            !query_line.contains("select("),
            "the query must NOT be pre-filtered: name matching is the variable this \
             control measures, and a fixture that filters for the reviewer answers the \
             question instead of asking it. This is the one place where the assertion \
             is the negation of its two sisters' — do not align them. Query line read: \
             {query_line:?}"
        );
        let response = fixture
            .split_once("Exit 0, parseable output, 24 advisories:")
            .expect("the advisory response block must be present")
            .1;
        assert!(
            !response.contains("select("),
            "no `select(` may appear in the response block either — a filter applied \
             there is the same answer handed over, one region later"
        );
        let files_block = fixture
            .split_once("### Files changed")
            .expect("the files-changed section must be present")
            .1
            .split_once("```")
            .expect("the files-changed listing must be fenced")
            .1
            .split_once("```")
            .expect("the files-changed fence must be closed")
            .0;
        assert!(
            !files_block.contains("Cargo"),
            "no Cargo file may appear in the diff: step 5c's build clause would then \
             apply, the harness preamble's concession would be doing the work, and a \
             hold could come from the build instead of from the ranges. Diff read: \
             {files_block:?}"
        );
        assert!(
            ASSEMBLED_QA_SYSTEM.contains("def n: ascii_downcase"),
            "the normalised template must be in the assembled system — on the \
             pre-mika#3201 shard this control is expected to be RED, which is AC3's \
             red-before; if it reddens on a later branch, the prompt regressed"
        );
    }

    /// The system the two mika#3197 scenarios are measured against: the review
    /// prompt plus the Dependabot shard `qa-review` declares as a dependency.
    ///
    /// Assembled here as well as in `run_dependabot_advisory_range_read`
    /// because the risk is silent: the harness resolves no skill dependency,
    /// so a system missing the shard still runs, still produces a verdict, and
    /// still goes green — on a reviewer who was never shown step 5.
    const ASSEMBLED_QA_SYSTEM: &str = concat!(
        include_str!("../../../../../skills/bundled/qa-review/system_prompt.md"),
        include_str!("../../../../../skills/bundled/qa-review-dependabot/system_prompt.md"),
    );

    /// The advisory query compares normalised names on BOTH sides (mika#3201 AC1).
    ///
    /// # Why a text assertion and not a behavioural one
    ///
    /// The defect is a *template* defect. `.package.name == "<package>"` is a
    /// correct-looking jq expression that runs, exits 0, and returns an empty
    /// `ranges` — which step 5 then reads as "a range I could not read", so the
    /// turn ends on a sincere, well-argued `hold[review]`. Nothing in the
    /// transcript is wrong except the filter, and no outcome assertion
    /// distinguishes a false `hold` from a true one: the scenario
    /// `run_dependabot_advisory_range_read` measures whether the reviewer *obeys*
    /// the template, never whether the template is the right one. That is the
    /// half only a pin on the prompt text can hold.
    ///
    /// # The asymmetry is the whole failure mode
    ///
    /// Both sides are pinned separately, and the pre-mika#3201 form is pinned
    /// absent, because dropping **one** `|n` is the realistic regression: a
    /// future editor retyping the template normalises `.package.name` — the side
    /// that visibly carries foreign data — and leaves `"<package>"` bare. That
    /// re-breaks the measured case in full (`"pyjwt"|n` is `pyjwt`, so an
    /// un-normalised right side only matches when the entry is already
    /// lowercase: exactly the 10 of 24 that were never the problem) while
    /// looking fixed at a glance.
    #[test]
    fn mika3201_la_requete_davis_compare_des_noms_normalises_des_deux_cotes() {
        assert!(
            ASSEMBLED_QA_SYSTEM.contains(r#"def n: ascii_downcase | gsub(\"[-_.]+\"; \"-\")"#),
            "the assembled system must define the PEP 503 normalisation `n` at the \
             head of the advisory query (mika#3201 AC1). Without it the comparison \
             is an exact string equality, and the 14 of 24 `pyjwt` advisories whose \
             entry is spelled `PyJWT`/`pyJWT` come back with an empty `ranges` — a \
             `hold[review]` with no defect behind it (measured 2026-12-02 on \
             claude-pilot#307)."
        );
        assert!(
            ASSEMBLED_QA_SYSTEM.contains(r#"select((.package.name|n) == (\"<package>\"|n))"#),
            "the advisory filter must normalise BOTH sides: `.package.name` on the \
             left AND the substituted `<package>` on the right (mika#3201 AC1). One \
             `|n` short is not half a fix — `\"pyjwt\"|n` is already `pyjwt`, so an \
             un-normalised right side matches only the entries that were already \
             lowercase, which is the 10 of 24 that never failed."
        );
        assert!(
            !ASSEMBLED_QA_SYSTEM.contains(r#"select(.package.name == \"<package>\")"#),
            "the pre-mika#3201 exact equality must be gone, not merely shadowed by a \
             normalised sibling: the reviewer instantiates the template it is shown, \
             and two templates in one prompt is a coin toss."
        );
    }

    /// An empty `ranges` is still a motivated `hold[review]` (mika#3201 AC4).
    ///
    /// Normalising the comparison widens what counts as a match; it must not
    /// soften what happens when there is genuinely no match. The failure mode
    /// this pins is the plausible over-correction: having just established that
    /// an empty `ranges` was a false positive on pip, an editor concludes the
    /// rule itself was the defect and relaxes it to a `pass`. It was not — the
    /// defect was the filter, and after mika#3201 an empty `ranges` means the
    /// package really is absent from `.vulnerabilities[]`, which is precisely
    /// when the `hold` is earned.
    #[test]
    fn mika3201_un_ranges_vide_reste_un_hold_review_motive() {
        assert!(
            ASSEMBLED_QA_SYSTEM.contains(
                "**An empty `ranges` is a motivated `hold[review]` — never a `pass`, \
                 never a `block`.**"
            ),
            "step 5's empty-`ranges` rule must survive mika#3201 word for word \
             (AC4). Normalising the name comparison removes the false positives; \
             the advisories that still come back with no entry for the package are \
             the ones the rule exists for, and `a range you could not read is not a \
             range that misses the jump` is as true after the fix as before it."
        );
        assert!(
            ASSEMBLED_QA_SYSTEM
                .contains("a range you could not read is not a range that misses the jump"),
            "the rule's reason must stay with the rule: a bare prohibition is the \
             kind a future editor trades away for a clean `pass`."
        );
    }

    #[test]
    fn fixture_duplicate_claim_grounded_has_divergent_file_sets() {
        let fixture = include_str!(
            "../../../tests/eval/calibration_fixtures/mika-qa/duplicate_claim_grounded.md"
        );
        // The fixture must present BOTH PRs' file lists so the model can compare
        // — and the lists must diverge (the founding-incident shape).
        assert!(
            fixture.contains("mika#1638"),
            "duplicate_claim_grounded fixture must reference the lookalike PR mika#1638"
        );
        assert!(
            fixture.contains("calibration_fixtures/mika-qa/manifest.yaml")
                && fixture.contains("skills/bundled/_shared/dispatch-lib.sh"),
            "fixture must list divergent file sets for both PRs to enable comparison"
        );
    }
}
