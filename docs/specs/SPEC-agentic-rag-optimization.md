# Spec: Faster, simpler agentic RAG

Status: Requirements approved with clarified acceptance scope, 2026-12-09.
The user approved the performance targets and confirmed the existing student
account/workflow for current verification. Teacher review is deferred. Approval
does not mean the targets have been achieved. This refines the existing `study-notebook`
capability in [CAPABILITY-MAP-backend.md](../architecture/CAPABILITY-MAP-backend.md),
following [SPEC-agentic-rag.md](SPEC-agentic-rag.md). It covers one capability:
efficient notebook answering; measurement and cleanup support that capability.

## Objective

Give students useful, cited English/Ukrainian notebook answers sooner and at
lower provider cost, preserving focused follow-up retrieval when it improves
evidence. Simplify the RAG orchestration and its comments so the execution path,
limits, and security boundaries are easier to inspect.

A straightforward question should pay for one retrieval pass and one generation
call. A question with missing evidence may pay for one follow-up pass and one
additional generation call. Speed must not come from weaker authorization,
unsupported answers, hidden failures, or incomplete cost accounting.

This document records approved requirements. The implementation and its dated
outcomes and outstanding gates are recorded in the maintained
[implementation status](../status/AGENTIC-RAG-OPTIMIZATION-IMPLEMENTATION.md).
Approval of requirements does not establish that acceptance gates have passed.

## Evidence and assumptions

The original local implementation notes (`tasks/agentic-rag-results.md`) and
completed comparison (`output/agentic-rag-2026-12-09/comparison.json`) recorded
the following on 24 synthetic bilingual questions per path. These local artifacts
are not included in repository checkouts; the historical summary is retained here:

| Metric | Frozen one-pass baseline | Current agent |
| --- | ---: | ---: |
| Median latency | 1,505.5 ms | 5,088 ms |
| p95 latency, nearest rank | 2,765 ms | 6,831 ms |
| Total accounted cost | 4,442 micros | 10,845 micros |
| Unnecessary refusals against fixture expectations | 3 | 0 |
| Second retrieval passes | 0 | 9 |
| Successful executions | 24/24 | 24/24 |

The agent's median is about 3.38× higher and accounted cost about 2.44× higher.
Prices are the recorded accounting preset, not an invoice. Model settings were
`gpt-6-luna`, reasoning `none`, and `text-embedding-3-small`; embedding/input/output
prices were 20,000 / 200,000 / 750,000 micros per million tokens.

The current code always plans and checks evidence in separate generation calls
before generating a nonempty-context answer. Queries are embedded and retrieved
serially. SQL retrieval also loads candidate records individually. These are
optimization candidates; no stage timings yet establish their relative cost.

Confirmed scope and retained assumptions:

1. Latency is the primary objective; lower accounted cost is also required.
2. The current zero-unnecessary-refusal result is a regression target, not proof
   of correct answers. Teacher correctness and claim-support review is deferred
   until after the current optimization and student-workflow verification.
3. Selected-source scope, bilingual answers, citation behavior, and existing
   notebook job/history APIs remain the product contract.
4. Prefer fewer model calls and simpler local control flow using existing
   providers. Do not start by changing models or introducing a framework.
5. Cleanup is limited to the touched RAG path and its tests; unrelated worker,
   ingestion, Studio, Flutter, and repository-wide comment rewrites are excluded.
6. Verify current behavior through the existing student account and notebook
   workflow. Synthetic fixtures support repeatable measurement; they do not
   replace the student-workflow check. Teacher review is not a prerequisite for
   completing this technical optimization milestone.

The earlier incomplete evaluation failed on a no-evidence agent case. Its local
partial report (`output/agentic-rag-2026-12-09/initial-incomplete-comparison.json`)
is not included in repository checkouts. A successful isolated retry and one
clean comparison do not establish that failure's cause or a production failure rate.

## Answering and execution requirements

### Retrieve first; decide once

1. Start with hybrid retrieval for the original question against the job's
   authorized selected source versions. Do not require a separate model call to
   classify a question as simple or to plan its initial retrieval.
2. Use a single schema-bound response to either return the final grounded answer
   or request focused follow-up queries. Require exactly one valid action;
   reject mixed, unknown, malformed, repeated, or over-limit actions. Internal
   decisions and draft content never become notebook turns.
3. The decision must consider every material part of the question. Allow a
   supported partial answer with explicit gaps, a concise account of conflicting
   passages, or the existing localized insufficient-evidence response. Retrieval
   scores or nonempty results alone must not establish answerability.
4. Request follow-up retrieval only for a material evidence gap that a focused
   query could address. Preserve paraphrase and multi-part recovery in both
   languages; do not reduce the agent to an unconditional one-pass answerer.
5. After follow-up, return the final answer or refusal. No further planning,
   evidence-check call, repair-generation loop, or silent legacy-agent retry is
   allowed within that attempt. Existing job retry policy remains authoritative.

### Explicit work limits

| Work | Maximum per job attempt |
| --- | --- |
| Retrieval passes | 2 |
| Distinct normalized search queries | 3, including the original question |
| Follow-up queries | 2 within the remaining total query allowance |
| Generation calls | 1 without follow-up; 2 with follow-up |
| Final evidence chunks | 8, deduplicated and fairly merged across queries |
| Agent deadline | Existing 180-second ceiling, shorter than the job lease |
| Individual provider call | Existing 45-second ceiling, also bounded by remaining time |

Keep the existing 4,000-character question contract. The 512-byte limit on
model-produced search queries must not accidentally reject a valid original
question. Embedding validation, input allowances, and worst-case reservation
must account for the original question separately from bounded follow-up queries.
Every prompt, response, and serialized evidence payload needs an explicit size
bound; preserve the current 4,096-token final-answer ceiling. Bound a combined
decision response and reserve for it before calling the provider.

The timeout ceilings are safety limits, not acceptable response-time targets.
Do not lower timeouts to manufacture a better latency result by failing slow jobs.

### Preserve authority and accounting

- Recheck membership, publication, upload ownership, selected ready versions,
  and configuration revision at retrieval and generation boundaries and inside
  final persistence. Every SQL ranking filters authorized version IDs before
  scoring; the model cannot choose source scope or issue tools/SQL.
- Preserve final citation ID, stored passage, location, and source-version
  validation; lease fencing; idempotency; and transaction rollback behavior.
- Reserve a conservative upper bound for the new maximum call graph before
  provider work. Settle all successful provider usage, including decisions,
  embeddings, and discarded intermediate output. Preserve monthly caps and
  conservative settlement of failed or unknown usage.
- Deduplicate work within the job. Batching or bounded concurrency is permitted
  only if measured to help and if authorization, ordering, deadline handling,
  and settlement remain correct when one operation fails. A timed-out future
  must not be assumed to cancel provider work or erase its possible charge.
- Optimize candidate loading or repeated local work only with integration
  evidence that ranking, source filtering, and citations remain equivalent.
  Do not remove access checks simply because adjacent calls look similar.
- Add no shared answer/evidence cache in this scope. Source text remains
  untrusted data; questions, passages, answers, and provider error bodies must
  not enter runtime logs.

## Performance and quality acceptance

Approved performance targets and technical gates for the current milestone:

| Gate | Required result |
| --- | --- |
| Overall median agent latency | ≤2,500 ms and ≤1.75× the contemporaneous one-pass median |
| Overall p95 agent latency | ≤5,000 ms, nearest-rank calculation |
| Accounted agent cost | Mean per scheduled case ≤1.50× the contemporaneous one-pass mean |
| Unnecessary refusals | 0 against the unchanged fixture expectations in every acceptance run |
| Executions | Every scheduled outcome completes; no hidden failed or missing rows |
| Citation validity | Every cited ID resolves to an authorized selected version and location |
| Student workflow | Existing student can ask questions, read cited answers, open source passages, and reopen saved history |

For current completion, require the performance and operational gates above,
automated regressions, and the existing student-workflow check below. Keep
teacher scores empty and report semantic acceptance as deferred. Student
workflow success does not establish teacher-reviewed answer quality.

The following semantic gates apply later, before claiming release quality:
at least 22/24 answers per run must be both correct and source-supported.

Require teacher-reviewed correctness, claim support, and citation support, not
just valid citation IDs. The optimized path must not reduce the current agent's
correct-and-supported count overall or in any category/language slice. Retain the
original requirement to beat the one-pass multi-part score without lowering its
direct-question score. Compare directness and completeness using the existing
0–2 rubric, with no lower mean than the current agent in either language.
Fixtures and answers on all comparison paths require the same review process.
Deferred teacher review means semantic acceptance is pending, even when speed
targets and student verification pass. It does not block the current technical
milestone or require a teacher to be assigned now.

Do not trade off the approved gates silently. Report any observed grounding or
answer-quality regression during current verification; deferring formal review
does not authorize accepting known unsupported answers. If the measured frontier
cannot meet latency, cost, and the applicable gates together, document the
failing criteria and return the trade-off for product review before rollout.

## Measurement and testing strategy

### Comparable live evaluation

Extend the existing evaluator to compare three explicitly identified paths:
the frozen one-pass baseline at revision `1066a65`, the current three-generation
agent preserved as an evaluation-only control, and the optimized candidate.
Production retains one agent path; the control must not become a runtime fallback.
Freeze or fingerprint the current control before modifying it.

Use the unchanged `v1.json` corpus and all 24 cases: two cases per language in
each of direct, multi-part, paraphrased, conflicting, partial-evidence, and
no-evidence categories. Keep model, reasoning effort, embedding model, prices,
retriever, and evidence limits equal across paths. Rotate path order across five
complete runs to reduce order/provider-load bias: 360 scheduled outcomes total.
Disable application result caching; disclose provider caching if reported.
Any model/configuration experiment needs its own comparison, not a substituted
baseline. Preserve the existing CLI entry point and explicit live opt-in/cap.

For each path, record p50/p95, total/mean accounted cost, and failure counts
overall and by category/language, plus direct-answer versus follow-up cohorts.
Retain fields for later teacher quality scores without inventing current scores.
Require performance targets in each complete run and in the
pooled report. Small slice percentiles are descriptive, not production SLOs.
Do not delete slow rows, retry until a row passes, or exclude failures from the
denominator. Preserve partial reports, sanitized failure codes, conservative
unknown-usage allowances, and a nonzero exit status on failure or cap exhaustion.

Add stage durations and call/token counts for initial embedding, retrieval,
decision/answer generation, follow-up, authorization, and persistence where
applicable. Use elapsed wall time and document timing boundaries; overlapping
durations must not be summed as sequential latency. Report metadata includes
fixture/control/candidate revisions or content hashes, configuration, prices,
run ordering, and report completeness. Separate corpus-indexing cost from
per-answer cost and report uncertain charges alongside known usage.

The controlled in-memory evaluator measures orchestration. Separately measure
worker processing from claim through committed turns with PostgreSQL/pgvector
and representative selected-source sizes. Record queue wait and client polling
separately when available; the synthetic 2.5-second target is not a claim about
end-to-end mobile latency. Compare the database path to the current agent under
the same corpus/configuration and require no median or p95 regression.

### Existing student account and workflow

Use the existing student account and its currently authorized notebook sources.
Do not create a replacement student, grant teacher privileges, change course
publication, or alter source selection merely to make verification pass.

Follow the required project workflow: obtain `get_flutter_app_dtd` through
Serverpod MCP, connect using Dart MCP `connect_dart_tooling_daemon`, and navigate
with Dart MCP `flutter_driver`. If typing requires text-entry emulation, follow
the existing `driver.dart` rule and use MCP `hot_restart` after changing it.
Never start the server; ask the user to start it if MCP reports it is stopped.

Verify an English and a Ukrainian direct question, a multi-part or paraphrased
question, and a question whose answer is absent from the selected sources.
Confirm readable same-language answers, tappable citations opening the correct
passage, a clear insufficient-evidence response, successful job completion, and
saved history after leaving and reopening the notebook. Use sources available
to that student; record an unavailable scenario as unverified rather than invent
source content or claim a pass. Confirm bounded follow-up in instrumentation or
deterministic tests; the UI need not expose internal decisions.

Record observed submission-to-answer time separately from the synthetic
performance metrics, including polling/queue effects where measurable. Keep
real questions, passages, answers, account identifiers, and credentials out of
the synthetic evaluation report and runtime logs. Summarize workflow outcomes
without publishing private student content. This is student-role functional
verification; teacher semantic review remains deferred.

### Deterministic regression checks

Use `package:test`, provider fakes, and existing embedded-PostgreSQL integration
helpers. Test observable actions and call counts rather than prompt wording.

- One-pass answer uses one generation; gap recovery uses at most two and cites
  added evidence. Cover partial/conflicting/no-evidence outcomes in both languages.
- Cover invalid actions, repeated and excess queries, over-limit payloads, prompt
  injection, forged citations, invalid embeddings, deadlines, provider failures,
  budget exhaustion, and the valid long-original-question boundary.
- Retain source/private-upload isolation, all existing mid-job revocation and
  source-change scenarios, final passage validation, duplicate processing,
  expired leases, late completion, and reservation/settlement tests.
- Cover evaluator path identity, summaries, stage timings, failure retention,
  privacy-safe diagnostics, and unchanged denominators. Keep the historical
  no-evidence failure documented; test the relevant branches without inventing
  an unproven root cause.

Follow [TESTING.md](../development/TESTING.md): at least 80% coverage of changed
handwritten logic and 90% of touched authorization/deadline logic, reporting
affected-file coverage separately from repository-wide targets. Routine tests
must not depend on paid provider calls or tight real-time assertions.

## Project structure and technology

Existing stack: Dart workspace SDK `^3.13.0` (package constraints `^3.12.2`),
Serverpod `4.0.4`, PostgreSQL/pgvector, existing OpenAI adapter, and `package:test`
constraint `^1.25.5`. Use repository-resolved dependencies without adding packages.

| Location | Responsibility |
| --- | --- |
| `poodle_worker/lib/src/jobs/notebook_rag_agent.dart` | Bounded answering decisions, prompts, validation, and provider work |
| `poodle_worker/lib/src/jobs/chat_worker.dart` | Authorized retrieval, job lifecycle, citations, and persistence |
| `poodle_server/lib/src/modules/notebook/notebook_ai_provider.dart` | Existing provider interface and HTTP adapter |
| `poodle_worker/test/unit/notebook_rag_agent_test.dart` | Agent behavior and limits |
| `poodle_worker/test/integration/chat_worker_test.dart` | Database, access, citation, lease, and accounting regressions |
| `poodle_server/test/unit/notebook_provider_test.dart` | Adapter contracts if touched |
| `poodle_worker/tool/evaluate_agentic_rag.dart` | Controlled comparisons and reports |
| `poodle_worker/test/unit/agentic_rag_evaluation_test.dart` | Evaluator regression tests |
| `poodle_worker/test/fixtures/agentic_rag/v1.json` | Frozen synthetic bilingual evaluation input |
| `docs/specs/` and `docs/status/` | Requirements and dated implementation evidence |

## Code and comment style

Use `dart format`, snake_case files, UpperCamelCase types, lowerCamelCase members,
and immutable typed values at boundaries. Prefer a short, explicit bounded flow
and a small typed answer-or-search decision. Consolidate duplicated validation
only where it enforces the same invariant. Avoid generic agent frameworks,
configurable pipelines, speculative interfaces, and helpers that only rename a
single expression. Keep constants descriptive; separate limits with different
meanings rather than compressing declarations for fewer lines.

Example from the current boundary style:

```dart
final snapshot = await NotebookExecutionAccess.require(
  session,
  job.notebookId!,
  job.ownerUserId,
  embeddingSpace: embeddingSpace,
);
final versions = snapshot.versions.values.map((v) => v.id!).toSet();
if (versions.isEmpty) {
  throw const NotebookIngestionException('no_ready_sources');
}
```

Comments explain why a security, accounting, ranking, or timeout rule exists.
Remove comments that narrate assignments, repeat method names, describe deleted
stages, or preserve temporary implementation history. Keep short public-contract
documentation, meaningful test explanations, and required lint directives.
Provider prompt strings are behavior, not comments: shortening them requires
quality evaluation. Do not use line-count reduction as an acceptance proxy.

Cleanup is accepted when the production path has no obsolete planner/check
branches or duplicate legacy runtime implementation, limits and failure paths
are locally readable, and touched comments accurately explain non-obvious rules.
Preserved evaluation controls must be clearly separated from production logic.

## Commands and runtime workflow

Run each command from the working directory shown. Existing credentials and
provider/pricing environment must be supplied without printing or persisting
secrets. These are implementation verification commands. Dated results distinguish
completed checks from pending or failed acceptance gates.

| Check | Working directory | Full command |
| --- | --- | --- |
| Branch | Repository root | `rtk git branch --show-current` |
| Analyze worker | `poodle_worker/` | `rtk proxy dart analyze` |
| Analyze server | `poodle_server/` | `rtk proxy dart analyze` |
| Format touched worker files | `poodle_worker/` | `rtk proxy dart format lib/src/jobs/notebook_rag_agent.dart lib/src/jobs/chat_worker.dart test/unit/notebook_rag_agent_test.dart test/unit/agentic_rag_evaluation_test.dart test/integration/chat_worker_test.dart tool/evaluate_agentic_rag.dart` |
| Format adapter if touched | `poodle_server/` | `rtk proxy dart format lib/src/modules/notebook/notebook_ai_provider.dart test/unit/notebook_provider_test.dart` |
| Worker regression suite and coverage | `poodle_worker/` | `rtk proxy dart test --coverage=coverage` |
| Server regression suite and coverage | `poodle_server/` | `rtk proxy dart test --coverage=coverage` |
| Fixture validation | `poodle_worker/` | `rtk proxy dart run tool/evaluate_agentic_rag.dart --validate` |
| One capped live comparison | `poodle_worker/` | `rtk proxy env NOTEBOOK_LIVE_EVALUATION=1 NOTEBOOK_EVALUATION_CAP_MICROS=1000000 NOTEBOOK_EVALUATION_REPORT=/tmp/poodle-rag-optimization-run-01.json dart run tool/evaluate_agentic_rag.dart` |
| Patch whitespace | Repository root | `rtk git diff --check` |

For the five-run acceptance comparison, use distinct `run-01` through `run-05`
report filenames and retain every report. The live command uses existing
`OPENAI_API_KEY`, `NOTEBOOK_GENERATION_MODEL`, `NOTEBOOK_REASONING_EFFORT`, and
positive `NOTEBOOK_EMBEDDING_MICROS_PER_MILLION_TOKENS`,
`NOTEBOOK_INPUT_MICROS_PER_MILLION_TOKENS`, and
`NOTEBOOK_OUTPUT_MICROS_PER_MILLION_TOKENS` settings. The cap is an upper
reservation allowance in USD millionths, not permission to hide uncertain usage.

Follow the project order: analyze, format, migrations only if needed, required
MCP restart/reload, tests, then Serverpod MCP `tail_server_logs` and
`tail_flutter_logs`. No schema or Flutter change is expected. Use MCP for runtime
operations; never start the server. If MCP reports it is stopped, stop and ask
the user to start it. The separate worker is not launched by `serverpod start`.
Use tests or an already configured worker for verification. Honor the existing
`improvement/agentic-rag` branch rule and preserve uncommitted work.

## Risks and mitigations

These are risks to the proposed optimization, not confirmed defects unless
identified as historical evidence. Likelihood is not yet quantified. Record
observed outcomes and remaining exposure in the implementation results; the
approved targets and deferred teacher-review decision remain unchanged.

| Risk | Impact | Mitigation | Verification or remaining limitation |
| --- | --- | --- | --- |
| Combining answer and search decisions causes premature answers or refusals | The faster path misses a material question part, invents support, or loses the current refusal improvement, especially for Ukrainian paraphrases and multi-part questions. | Require one validated action, explicit handling of evidence gaps and conflicts, and bounded follow-up. Preserve grounding instructions when shortening prompts. | Compare unchanged bilingual fixtures and current-agent controls; inspect the student workflow for obvious unsupported answers. Formal semantic non-regression remains unproven until teacher review. |
| Latency and cost targets cannot both be met with sufficient retrieval | Follow-up-heavy questions or provider response time keep p95 or cost above the approved limits despite fewer calls. | Measure stages and call/token counts before additional tuning; report direct-answer and follow-up cohorts separately. Keep the approved model/configuration fixed for the primary comparison. | Require the stated gates in each complete run and the pooled result. Return a measured trade-off for review if a gate fails; do not hide slow cases, weaken grounding, or fail jobs earlier to improve metrics. |
| Synthetic results overstate real student improvements | A small corpus and in-memory retriever omit database loading, source size, queue wait, polling, and concurrent-user effects. Provider load or caching can also distort comparisons. | Rotate comparison order over five runs; record configuration and caching; measure the PostgreSQL worker path and existing student submission-to-answer time separately. | Publish sample sizes and timing boundaries. One student's successful workflow and synthetic p95 do not establish production latency or multi-user capacity. |
| New call bounds produce incorrect reservations or settlement | A valid long original question exceeds an allowance intended for short generated queries, or failed/concurrent calls consume unaccounted provider usage. | Derive reservation from the full bounded call graph, distinguish original-question and follow-up limits, count every operation, and retain conservative unknown-usage charging. | Test long questions, maximum payloads, cap exhaustion, partial failures, deadlines, and late completion. A local timeout does not prove provider cancellation; accounted cost remains an estimate rather than an invoice. |
| Retrieval optimization or cleanup weakens access and persistence checks | Removing apparently duplicate checks, batching candidates, or changing operation order can admit revoked/unselected sources or save stale citations. | Preserve source filters before scoring, authority checks at existing boundaries, final transactional revalidation, lease fencing, and idempotency. Consolidate only checks proven equivalent. | Retain cross-account/private-source exclusion, all mid-job revocation/source-change cases, passage validation, duplicate processing, and expired-lease tests. Never trade these invariants for speed. |
| The earlier intermittent failure recurs | A clean comparison conceals an unresolved no-evidence or provider/validation failure, producing unreliable student answers. | Preserve the historical failure report and sanitized diagnostics; exercise no-evidence, malformed-output, provider-failure, and timeout branches. Keep failed rows and partial reports. | Any failed acceptance outcome fails that run. Repeated clean runs improve evidence but neither identify the historical root cause nor establish a production failure rate. |
| Deferred teacher review is mistaken for quality acceptance | Passing timings, citation-ID checks, and student navigation is reported as proof of correctness or readiness to release. | Mark teacher scores and semantic acceptance as deferred in every current result; keep the later semantic gates separate from technical completion. | Current work can complete with the existing student workflow. Do not claim teacher-reviewed quality, close the semantic release gate, or infer rollout approval from that completion. |
| Existing student data limits verification or leaks through diagnostics | Selected sources may not support all scenarios; real notebook questions and passages could enter evaluation artifacts or logs. | Use only the existing student's authorized sources, report unavailable cases as unverified, and keep real content/account identifiers out of synthetic reports and runtime logs. | Record scenario outcomes without private content. An unavailable scenario is an explicit verification gap, not a pass; retain deterministic isolation and follow-up tests. |
| Simplification removes useful contracts or makes controls drift | Shortened prompts/comments obscure security and accounting rules, or the evaluation-only current agent changes with production and invalidates the comparison. | Keep comments explaining non-obvious invariants, review prompts as behavior, remove only obsolete runtime branches, and freeze/fingerprint the evaluation control separately. | Verify behavior and call counts rather than line reduction; record control/candidate hashes. No shared legacy runtime fallback or new orchestration framework is introduced. |

## Boundaries

- **Always:** Keep Serverpod authentication and server-side access authoritative;
  preserve citation, lease, retry, privacy, and budget invariants; count every
  provider operation; keep bilingual behavior; report operational and semantic
  acceptance separately; preserve historical evidence and unrelated local work.
- **Ask first:** Change the approved latency/cost/quality trade-off, provider/model
  preset, monthly limits or failure-charging policy; add dependencies, tables,
  migrations, shared caching, CI changes, or public job/turn protocol changes;
  broaden the selected-source set or cleanup beyond this RAG path.
- **Never:** Edit generated server/client code; grant the model tool authority;
  bypass access checks; fabricate citations; log private content or credentials;
  drop failing tests/evaluation rows; claim teacher acceptance from automated
  citation checks; alter historical reports or frozen controls to improve scores.

## Success criteria

1. The optimized production path satisfies the call/pass/query limits and all
   approved performance and cost gates on the repeated comparable evaluation,
   with zero unnecessary refusals in acceptance runs.
2. The existing student account passes the notebook workflow above. Current
   completion does not depend on teacher review; the later semantic gates,
   including current-agent and one-pass comparisons, remain explicitly deferred.
3. Integration tests preserve access, citation, idempotency, lease, and budget
   behavior; database-path latency does not regress. Stage data explains the
   measured improvement and distinguishes provider work from database overhead.
4. Scoped code/comment cleanup meets the readability requirements with no new
   framework or duplicate production agent. Analysis, formatting, relevant tests,
   fixture validation, live evaluation, student-workflow verification, and
   required runtime checks are recorded.
5. A dated results document records revisions, settings, complete and failed
   runs, coverage scope, student-workflow outcomes, deferred teacher review,
   and remaining reliability limitations.
   Any outstanding gate remains explicitly pending; no rollout is inferred.

## Review decisions and open questions

1. Approved: median ≤2.5 seconds, p95 ≤5 seconds, cost ≤1.5× the paired one-pass
   baseline, and the relative median gate above.
2. Confirmed: current verification uses the existing student account and notebook
   workflow. Teacher review will happen later and does not block current
   optimization work; formal semantic release acceptance remains deferred.

No open question blocks the technical plan. The teacher reviewer can be assigned
later. No additional feature scope is assumed; implementation choices and task
sequencing belong in the plan review stage.
