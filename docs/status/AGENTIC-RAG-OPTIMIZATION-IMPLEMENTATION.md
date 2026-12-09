# Agentic RAG optimization implementation

Checkpoint: 2026-12-09. Implements [SPEC-agentic-rag-optimization.md](../specs/SPEC-agentic-rag-optimization.md).

The retrieve-first RAG path and its behavior-preserving component refactor are
implemented. Current worker regression checks pass. The last recorded live
evaluation predates the component refactor: its median improved over the previous
agent, but reliability, cost and database latency gates failed. The refactor has
no new live measurement and does not resolve those gates. Rollout acceptance and
student workflow verification remain open; teacher semantic review is deferred.

See [architecture and migration](../architecture/AGENTIC-RAG.md) for the application
boundaries and [worker development](../development/worker.md#agentic-rag-regression-checks)
for repeatable checks.

## Answering flow

1. Retrieve evidence for the original question from authorized selected source versions.
2. Make one structured generation call that chooses `answer` or `search`.
3. Return a cited answer, a supported partial answer with explicit gaps, a
   description of conflicting evidence, or a localized insufficient-evidence response.
4. When a material evidence gap warrants recovery, retrieve for one or two focused
   queries and make one final generation call. No third pass, repair generation
   or legacy-agent fallback is permitted.

The decision fields are `action`, `answer`, `citationIds`, `queries` and `gap`.
Malformed or mixed actions, repeated queries and invalid citations are rejected.
An empty answer with empty citations establishes refusal locally; the existing
saved-turn `insufficientEvidence` field remains unchanged.

| Bound | Maximum |
| --- | ---: |
| Original question | 4,000 Dart string code units (`String.length`) |
| Retrieval passes | 2 |
| Distinct normalized queries, including the original | 3 |
| Follow-up query | 512 UTF-8 bytes |
| Evidence chunks | 8, deduplicated and interleaved across rankings |
| Generation calls | 1 normally; 2 with follow-up |
| Output per generation | 4,096 tokens |
| Serialized model response | 65,536 bytes |
| Attempt / individual provider call | 180 / 45 seconds, bounded by remaining time |

## Security, persistence and accounting

The worker retains membership, publication, upload ownership, selected-version
and configuration checks at retrieval/generation boundaries and final persistence.
SQL filters authorized versions before ranking. Citation passage/location checks,
lease fencing, idempotency, transaction rollback and monthly budget enforcement
remain authoritative.

The worker now retains the first retrieved record for a chunk, matching evidence
merging. This fixes a reproduced case where a passage changed between passes:
final transactional validation now rejects the changed record rather than
persisting evidence different from the model's context.

Reservation covers the full two-generation call graph. The original question's
UTF-8 embedding allowance is separate from the smaller generated-query limit.
Prompts, evidence and responses have explicit bounds. Failed or unknown provider
usage retains conservative charging; a timeout does not imply cancellation.
No database schema, public API, dependency, shared cache or retrieval SQL change was added.

## Component refactor

The completed refactor reduces `notebook_rag_agent.dart` from 445 to 168 lines.
The public agent, answer type, retrieval callback, constants, reservation method,
deadline check and metrics getter remain compatible. The agent coordinates the
workflow and keeps citation validation at its existing point.

| Owner | Responsibility |
| --- | --- |
| `notebook_rag/protocol.dart` | Exact prompts and schemas; strict JSON decoding into immutable `NotebookRagSearch` or `NotebookRagResponse` decisions; query normalization and refusal text |
| `notebook_rag/evidence.dart` | Candidate validation and bounded round-robin merging, retaining the first record for each chunk ID |
| `notebook_rag/model_client.dart` | Existing provider capability selection, input/output allowances, embeddings and reported-usage validation |
| `notebook_rag/execution.dart` | Per-attempt deadline, bounded awaits, stage timings, call counts and usage totals |
| `notebook_rag/limits.dart` | Bounds shared by protocol, provider calls and reservation calculations |
| `notebook_pricing.dart` | Shared integer ceiling pricing for RAG, Studio and ingestion budgeting, plus the RAG reservation calculation |

The three regexes now have names and static instances in the protocol owner.
Their control-character, whitespace and Cyrillic rules are unchanged. Typed
decisions allow exhaustive workflow dispatch; validation guards remain explicit.

This is a worker application-layer change. Flutter Views, ViewModels and
repositories keep their current contracts. Database access, authorization,
reservations and settlement remain with the existing Serverpod worker code.
No database migration, new dependency or generated-code edit was needed.

The refactor preserves exact prompt/schema payloads, query and evidence limits,
first-occurrence evidence content, authorization order, error distinctions,
per-operation rounding and unknown-usage settlement. Follow-up timing retains
its documented overlap. The deadline continues after `run()` returns, allowing
the worker to enforce it before and inside persistence.

## Measurement implementation

The evaluator compares the unchanged one-pass baseline, a frozen evaluation-only
three-generation control and the optimized candidate over the same bilingual
24-case corpus. Five rotated runs schedule 360 outcomes. Reports preserve failed
and unrun cases, source hashes, settings, prices, calls, tokens, stage durations,
unknown-usage allowances and empty teacher-review fields.

Reporting uses arithmetic medians and nearest-rank p95. Reservations are saved
before corpus indexing and each attempt, using atomic file replacement. Late
provider completions cannot move charges into later rows. Original measurements
remain intact; corrected summaries record their source hashes. Isolated baseline
retrieval timing was missing in the measured runs and cannot be reconstructed;
the corrected runner captures it for future runs.

Stage metrics distinguish embedding, retrieval, generation, follow-up,
authorization and persistence where applicable. Follow-up and authorization
durations overlap child/parent stages and must not be summed as sequential work.

Both the controlled evaluator and PostgreSQL comparison now record
`candidateFilesSha256`: a sorted map from candidate source paths to their SHA-256
hashes. It includes the agent, shared pricing and every Dart file directly in
`lib/src/jobs/notebook_rag/`. `candidateSha256` hashes the UTF-8 JSON encoding of
that map, so moving logic out of the agent no longer removes it from provenance.
Worker/provider hashes remain separate where already recorded.

Earlier reports retain their original single-file candidate hashes. Do not
rewrite their evidence or pool them with reports from the new candidate
configuration. New measurements must record the refactored candidate's manifest.

## Verification and measured outcome

### Refactor verification

Checks completed on 2026-12-09 after the component extraction:

| Check | Result |
| --- | --- |
| Worker `dart analyze` | Passed with no issues |
| Dart formatting and `git diff --check` | Passed |
| Entire worker unit suite | 113 passed, including deterministic AI evaluation |
| Chat/Studio and ingestion integration suites | 45 passed against embedded PostgreSQL; one paid database comparison skipped because it requires explicit opt-in |
| Architecture document links | Passed |

Before extraction, 75 agent characterization tests passed against the original
implementation. The refactored suites pin exact prompts/schema key order and
literal English/Ukrainian refusal text; exercise query control characters and
UTF-8 boundaries, duplicate-heavy evidence ordering, price rounding, metrics on
failure, provider time caps and deadline enforcement after a successful answer.
Provenance tests detect changes to each extracted file and newly added RAG files.
Integration coverage retains source mutations, revocation, private-source
isolation, citation failures, retries, leases and conservative settlement.

The server and Flutter suites were not rerun for this worker-only refactor, and
coverage was not recollected. No paid provider evaluation or mobile walkthrough
was run. During the runtime check, Serverpod MCP hot reload returned
`Service connection disposed`; application reload was not verified. Restore the
user-managed `serverpod start` session before repeating runtime checks. Loading
the new worker code also requires the separate worker's normal process restart.

### Earlier optimization verification

The earlier optimization checkpoint recorded clean worker/server analysis and
formatting; 139 worker tests passed with two opt-in skips; 119 server tests passed with one
opt-in skip. Affected-file coverage was 100% for the agent, 99.44% for the chat
worker, 97.77% for the evaluator and 100% for evaluation metrics. Tests cover
bounded recovery, bilingual refusal, hostile/malformed output, source changes,
passage mutation, authorization, citations, deadlines and settlement.
These counts and coverage percentages describe that earlier source layout and
test selection; they are not the refactor's results or fresh whole-app coverage.

### Last recorded live measurements

Five controlled runs used `gpt-6-luna`, reasoning `none` and
`text-embedding-3-small`. All 360 outcomes were attempted.

| Path | Pooled median | Pooled p95 | Failed / scheduled |
| --- | ---: | ---: | ---: |
| One-pass | 1.234 s | 2.510 s | 0/120 |
| Frozen control | 4.157 s | 7.200 s | 2/120 |
| Optimized | 1.579 s | 4.470 s | 11/120 |

The candidate failed execution and cost gates in every run; two runs also exceeded
the 5-second p95 ceiling. Known candidate cost alone was 1.75× the one-pass cost,
above the 1.50× limit. Including conservative unknown-usage allowances, accounted
cost was 63.71×. These accounting estimates are not provider invoices. Failed
attempts remain in the denominator; zero recorded unnecessary refusals does not
establish answer quality.

The PostgreSQL/pgvector comparison attempted 96 outcomes at 14 and 140 selected
chunks. Candidate jobs succeeded in 41/48 cases versus 47/48 for the control.
At 14 chunks, candidate p95 regressed to 6.541 seconds from 5.923 seconds.
The database non-regression gate therefore failed despite faster pooled timings.
Worker timing covers claim through committed processing, excluding client polling
and post-commit inspection; it is not an end-to-end mobile latency measurement.

The source reports are local artifacts, excluded from repository checkouts:
`output/agentic-rag-optimization-2026-12-09/optimized-v2-pooled-corrected.json`
(controlled comparison) and
`output/agentic-rag-optimization-2026-12-09/database-comparison-corrected.json`
(PostgreSQL comparison). The tables and gate outcomes above retain their summary.
The failed trade-off requires product review before rollout. Student workflow
checks and deferred teacher correctness/claim-support review are not claimed as passes.

## Source locations

| File | Responsibility |
| --- | --- |
| [notebook_rag_agent.dart](../../poodle_worker/lib/src/jobs/notebook_rag_agent.dart) | Public API and bounded application workflow |
| [notebook_rag/](../../poodle_worker/lib/src/jobs/notebook_rag/) | Protocol, evidence, provider calls, execution state and shared bounds |
| [notebook_pricing.dart](../../poodle_worker/lib/src/jobs/notebook_pricing.dart) | Shared operation pricing and conservative RAG reservation |
| [chat_worker.dart](../../poodle_worker/lib/src/jobs/chat_worker.dart) | Authorized retrieval, reservations and transactional persistence |
| [evaluate_agentic_rag.dart](../../poodle_worker/tool/evaluate_agentic_rag.dart) | Capped three-path evaluation and per-attempt accounting |
| [evaluation_metrics.dart](../../poodle_worker/tool/evaluation_metrics.dart) | Candidate fingerprints, summaries, gates, pooling and durable report writes |
| [controls/](../../poodle_worker/tool/controls/) | Frozen agent and database comparison adapter; evaluation only |
| [notebook_rag_agent_test.dart](../../poodle_worker/test/unit/notebook_rag_agent_test.dart) | Agent behavior and limits |
| [protocol_contract.json](../../poodle_worker/test/fixtures/agentic_rag/protocol_contract.json) | Exact prompt/schema characterization fixture, separate from the frozen evaluation corpus |
| [jobs/notebook_rag/](../../poodle_worker/test/unit/jobs/notebook_rag/) | Evidence and execution boundary tests |
| [notebook_pricing_test.dart](../../poodle_worker/test/unit/jobs/notebook_pricing_test.dart) | Operation rounding and reservation boundaries |
| [agentic_rag_evaluation_test.dart](../../poodle_worker/test/unit/agentic_rag_evaluation_test.dart) | Reporting and accounting regressions |
| [chat_worker_test.dart](../../poodle_worker/test/integration/chat_worker_test.dart) | Database/security regressions and opt-in live comparison |
