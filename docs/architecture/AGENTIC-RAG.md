# Agentic RAG architecture and migration

Source checkpoint: 2026-12-09. This document describes the migration of notebook
question answering from classic one-pass RAG to the bounded agent and its
completed component refactor. Automated refactor checks pass; the last recorded
live acceptance gates remain unresolved. See the
[implementation status](../status/AGENTIC-RAG-OPTIMIZATION-IMPLEMENTATION.md)
for measured results and outstanding gates.

Requirements: [initial agentic RAG specification](../specs/SPEC-agentic-rag.md)
and [retrieve-first optimization specification](../specs/SPEC-agentic-rag-optimization.md).

## What changed from classic RAG

The original pipeline embedded the student's question, retrieved a fixed set of
passages once, and generated an answer. Its retrieval decision was complete
before the model inspected evidence. A missed concept or a question with several
parts could therefore produce an unnecessary refusal or an incomplete answer.

The agent can inspect the initial evidence and request focused retrieval for a
material gap. Application code validates that request and executes the same
authorized retriever. The model's autonomy is limited to answering or proposing
search query text within one job.

| Stage | Classic RAG | First agentic implementation | Current retrieve-first agent |
| --- | --- | --- | --- |
| Initial query | Original question | Model plans question parts and focused queries | Original question |
| Evidence decision | Answer generation after one retrieval | Separate model coverage check | Combined answer-or-search generation |
| Recovery | No additional retrieval | One bounded follow-up pass | One bounded follow-up pass |
| Generation work | One answer call when generating | Planner, coverage check, and final answer for nonempty evidence | One decision/answer call; one additional final call after follow-up |
| Final result | Cited answer or refusal | Cited answer, supported partial answer, or refusal | Cited answer, supported partial answer, conflict description, or refusal |

The first agent separated planning, coverage checking and answering, making
even straightforward questions pay for several model calls. The optimized path
removes the initial planner and combines the evidence decision with answering.
It retains focused recovery rather than always accepting the first retrieval.

These are implementation stages, not runtime modes. Production constructs one
`NotebookRagAgent`. The earlier agent is frozen under `tool/controls/` for
evaluation only; production has no legacy fallback or mode switch.

## Components and ownership

| Component | Responsibility |
| --- | --- |
| Flutter notebook ViewModel and repository | Submit a question with an idempotency key, poll job status, read history, and open cited passages |
| Serverpod notebook endpoint/service | Authenticate the owner, check notebook access, and enqueue the selected-source snapshot |
| PostgreSQL job records | Durable queue, lease ownership, retry state and completion status |
| `NotebookChatWorker` | Claim jobs, reserve budget, supply authorized retrieval, and transactionally persist validated results |
| `NotebookRagAgent` and its internal components | Coordinate the bounded workflow, decode answer/search decisions, merge evidence and account for provider work |
| Provider adapter | Server-side embeddings and schema-bound generation through the existing OpenAI adapter |
| PostgreSQL/pgvector retriever | Rank only authorized selected source versions using vector and lexical search |
| Existing ingestion pipeline | Produce ready versioned chunks with stable passage locations and embeddings |

The agent receives two application callbacks: `recheck()` and
`retrieve(query, vector)`. It has no database session, source-selection authority,
SQL tool, browsing tool or client credential. The worker controls both callbacks.

Flutter's MVVM boundary remains in the notebook UI. The agent is an application
workflow in the separate Dart worker; its protocol, evidence, model-call and
execution components have no View or ViewModel responsibilities.

```mermaid
flowchart TD
  UI[Flutter notebook] --> API[Authenticated Serverpod endpoint]
  API --> JOB[Durable chat job and source snapshot]
  JOB --> WORKER[Worker claim and budget reservation]
  WORKER --> FIRST[Embed original question and retrieve]
  FIRST --> DECIDE[Structured answer-or-search decision]
  DECIDE -->|answer| VALIDATE[Validate answer and citation IDs]
  DECIDE -->|validated search request| FOLLOW[Embed focused queries and retrieve once more]
  FOLLOW --> FINAL[Final generation: answer action only]
  FINAL --> VALIDATE
  VALIDATE --> COMMIT[Recheck access, lease and passages; commit turns and usage]
  COMMIT --> UI
```

Every retrieval and generation boundary includes application authorization
checks. The diagram omits repeated checks for readability; they remain part of
each operation. The final arrow represents client polling/history refresh.

## Job and source snapshot

`NotebookService.enqueueChat` validates the trimmed question and request key,
requires notebook ownership, and builds the private job payload from ready
selected sources:

```text
question
sourceIds
sourceVersions: source ID -> version number
configRevision
```

The service serializes creation with course, notebook and owner/request locks.
Repeating a request key for the same notebook question returns the existing job;
conflicting reuse is rejected. Provider work happens in the separate worker,
outside the endpoint request.

At execution, `_snapshot` calls `NotebookExecutionAccess.require` and compares
the current source set, version numbers and configuration revision with the
queued payload. It also checks embedding-space compatibility through that access
boundary. Revoked membership, unpublished content, unowned private uploads,
changed selection or changed versions cannot be repaired by the model choosing
another source.

Each question is a separate job. Saved conversation turns are available to the
UI, but prior turns are not automatically included in the agent's prompt.
Private messages, global search results and unselected sources are outside this
answering context.

## Hybrid retrieval and evidence merging

The agent first embeds the original question. Providers supporting
`NotebookQueryEmbeddingProvider` receive `embedQuery`; other compatible
providers receive `embed([question])`. Embeddings must contain one nonzero,
finite 1,536-dimensional vector and valid bounded usage counts.

For each query, the worker rebuilds the authorization snapshot and executes:

1. A pgvector cosine-distance ranking, ordered with `<=>`.
2. A lexical ranking using PostgreSQL `simple` text search and `ts_rank_cd`.

Both queries filter `sourceVersionId` before ranking and take at most 20
candidates. Chunk IDs break ties deterministically. Candidate records are loaded
and checked against the authorized versions; vector and lexical lists are then
combined with reciprocal rank fusion:

```text
score(chunk) = sum over rankings of 1 / (60 + one-based rank)
```

The worker supplies at most eight fused chunks per query. Across original and
follow-up queries, the agent interleaves rankings by position, deduplicates IDs
and retains at most eight chunks overall. This gives different queries a chance
to contribute evidence within the fixed context limit. It does not guarantee
that every question part has useful support; the model must still assess that.

Each context chunk carries its ID, stored location, text and optional source
title. The worker retains the first record for each ID, matching the agent's
first-occurrence merge. If a passage changes between passes, persistence compares
the stored row with the original context and rejects the mutation.

## Structured decision protocol

The agent supplies a strict JSON schema through
`NotebookStructuredGenerationProvider.generateStructured`. The existing adapter
sends the question and evidence as JSON, uses the Responses API schema format,
and requests `store: false`. Local validation remains mandatory after the
provider response.

The response has exactly five fields:

| Field | Contract |
| --- | --- |
| `action` | `answer` or `search` initially; only `answer` after follow-up |
| `answer` | Supported answer text, or empty for a search/refusal |
| `citationIds` | IDs from the final merged evidence; empty for a search/refusal |
| `queries` | One or two distinct focused queries for `search`; empty for `answer` |
| `gap` | A nonempty material gap for `search`, up to 256 characters; empty for `answer` |

For example, a synthetic recovery decision could be:

```json
{
  "action": "search",
  "answer": "",
  "citationIds": [],
  "queries": ["submission deadline extension conditions"],
  "gap": "The retrieved passages state the deadline but do not cover extensions."
}
```

A valid final refusal is:

```json
{
  "action": "answer",
  "answer": "",
  "citationIds": [],
  "queries": [],
  "gap": ""
}
```

The agent converts that empty answer into its English/Ukrainian refusal text and
sets the returned `insufficientEvidence` flag locally. A supported partial answer
has nonempty text and citations, with its missing parts stated in the answer.
Conflicting passages should be described without inventing a resolution.

Local checks reject unknown/extra fields, mixed actions, search after follow-up,
empty or over-limit queries, repeats of the original question, malformed usage
and citation IDs outside the merged evidence. Query identity is normalized by
trimming, lowercasing and collapsing whitespace. A valid JSON schema or citation
ID does not establish that the answer is correct or that a citation supports its
claim; those remain semantic evaluation concerns.

Questions and passages are untrusted data in the prompts. Neither can grant tool
authority or override selected-source restrictions. Prompts ask for direct,
same-language answers and explicit gaps, without exposing drafts or internal
search decisions as notebook turns.

## Bounds, deadlines and cost

| Work or payload | Current maximum |
| --- | --- |
| Original question | 4,000 Dart string code units (`String.length`) |
| Retrieval passes | 2 |
| Distinct normalized queries | 3, including the original question |
| Follow-up queries | 2, each at most 512 UTF-8 bytes |
| Final evidence | 8 chunks; each text at most 8,000 UTF-8 bytes |
| Serialized chunk tuple | 20,000 UTF-8 bytes |
| Generation calls | 1 initially; 1 additional call after follow-up |
| Generation input allowance | 200,000 tokens per call; checked using serialized bytes plus overhead |
| Generation output | 4,096 tokens per call; answer at most 12,000 Dart string code units |
| Serialized response JSON | 65,536 UTF-8 bytes |
| Attempt / provider call | 180 seconds / 45 seconds, each call bounded by remaining time |

The question's existing length contract is independent of the smaller byte limit
for model-generated queries. The implementation uses byte-based conservative
token allowances rather than a local tokenizer. It validates reported input and
output token counts against those allowances.

Before provider work, the worker reserves the worst-case cost of the original
embedding, two follow-up embeddings and two bounded generations. Prices are
configured in micros per million tokens, with integer ceiling rounding per
operation. The original embedding allowance is its UTF-8 byte length plus 32;
each follow-up allowance is 512 plus 32. Each generation reserves 200,000 input
and 4,096 output tokens.

`notebook_budget.dart` updates the existing UTC-month usage record under the
worker's transaction/lease checks. Successful settlement includes embeddings and
all generations, including discarded search decisions. Failure settlement
conservatively charges the reservation when actual usage is unknown.

The agent uses a monotonic stopwatch. Provider operations run sequentially, and
each await is bounded by the remaining attempt time. The worker checks the
deadline again before and inside final persistence. A local timeout does not
cancel remote work or prove that no charge occurred. Existing job retry policy
handles retryable failures; there is no within-attempt repair loop.

## Citation validation and atomic completion

Generation returns `NotebookRagAnswer`: answer text, citation IDs, refusal flag,
merged chunks, actual cost, retrieval-pass count and optional metrics. The worker
does not persist internal decisions or follow-up queries as conversation turns.

Inside the completion transaction, the worker:

1. Locks and fences the job against its lease token, status and expiry.
2. Revalidates access, selected versions and configuration.
3. Reloads every cited chunk and compares source/version IDs, content, block,
   location and page with the context used by the model.
4. Builds normal `NotebookCitation` records with source/version/location metadata.
5. Inserts the user and assistant turns with job-derived idempotency keys.
6. Settles usage and marks the job complete, clearing lease fields.

The transaction rolls back on a validation or deadline failure. Reprocessing a
completed or lease-lost job cannot append a duplicate answer. Citation passage
navigation continues through the existing authenticated citation service, which
checks current access when a student opens a passage.

## Migration compatibility

| Surface | Migration behavior |
| --- | --- |
| Source ingestion and embeddings | Existing ready versioned chunks remain the input; this orchestration change requires no re-embedding |
| Database schema | Existing jobs, turns, citations and usage records remain in use; no schema migration |
| Job payload | Same question/source-version/configuration snapshot |
| Serverpod API and generated client | Same ask/status/history/passage contracts |
| Flutter notebook and offline history | Same normal turns and citation presentation; no agent decisions added to UI state |
| Provider boundary | Structured generation contract added for explicit decision schemas and output ceilings; credentials remain server-side |
| Worker orchestration | Inline one-pass answering replaced with the bounded agent and authorized callbacks |
| Legacy implementations | Preserved as evaluation controls, never a production fallback |

The code migration follows this order: establish the one-pass control and
bilingual fixtures; introduce the structured provider contract; extract bounded
orchestration into the agent; wire worker callbacks and final persistence; then
replace separate planning/checking with retrieve-first decisions and measure
against both controls. Existing persisted history needs no conversion.

### Behavior-preserving component refactor

After the retrieve-first optimization, the public agent was reduced from 445 to
168 lines by extracting the focused components in the implementation map below.
The work first pinned current behavior with characterization tests, then moved
protocol/evidence rules, execution state and provider validation, and consolidated
pricing across RAG, Studio and ingestion budgeting.

The public constructor, `run()`, `NotebookRagAnswer`, retrieval callback,
constants, `refusal()`, `reservationMicros()`, `checkDeadline()` and metrics
remain compatible. Prompts/schemas, regex behavior, bounds, authorization order,
first-occurrence evidence retention and settlement rules remain unchanged.
Citation validation still produces the worker's `invalid_citations` outcome;
malformed protocol output still produces `invalid_response`.

This extraction requires no re-embedding, history conversion, database migration,
generated protocol/client update or Flutter UI change. New evaluation reports
fingerprint all extracted candidate files; previous reports keep their original
hashes. See [refactor verification](../status/AGENTIC-RAG-OPTIMIZATION-IMPLEMENTATION.md#refactor-verification)
for test scope and runtime limitations.

Code availability is distinct from deployment. The standalone worker must load
the new code through its normal process lifecycle; Serverpod API/Flutter reloads
alone do not replace a running worker. Any approved rollout must coordinate
worker replacement with existing leases, accounting and retry behavior. No
runtime switch or automatic fallback was added by this migration.

## Verification and release boundary

Deterministic tests cover direct answers, focused recovery, partial/conflicting
evidence, bilingual refusals, malformed actions, payload bounds, hostile content,
forged citations, deadline failures and cost settlement. Embedded PostgreSQL
tests retain cross-account isolation, revocation/source changes, passage
mutation, lease fencing and idempotent persistence.

The three-path live evaluator uses the unchanged 24-case bilingual corpus and
five rotated runs. Its reports preserve all failures and unknown charges, record
source/configuration hashes, and leave teacher scores empty. A separate
PostgreSQL comparison measures claim through committed processing at two source
sizes. These measurements do not establish end-to-end mobile or multi-user
latency.

The component refactor passed its automated worker checks. The last recorded
live reliability/cost gates and database p95 non-regression gate failed before
that refactor; no new paid comparison was run for the extracted implementation.
The existing student workflow is unverified, and teacher correctness/claim-support
review is deferred. The
[implementation status](../status/AGENTIC-RAG-OPTIMIZATION-IMPLEMENTATION.md)
records the evidence. The architecture must not be treated as rollout approval.

## Implementation map

`NotebookRagAgent` remains the public, single-use application workflow. Its
internal `notebook_rag/` components separate deterministic protocol and evidence
rules from provider operations and per-attempt execution state. The protocol
decodes model JSON into immutable answer/search decisions, and the agent uses
those decisions to coordinate the existing authorized callbacks.

The execution component keeps the deadline active through persistence and
preserves the metrics contract, including overlapping follow-up timing. Model
calls validate usage before recording costs. Shared notebook pricing rounds
each operation independently; database reservation and settlement remain with
the worker. Flutter Views, ViewModels and repository contracts are unchanged.

Candidate evaluation fingerprints cover the public agent, shared pricing and
all Dart files directly inside `notebook_rag/`. Reports include both the combined
hash and a sorted per-file hash manifest. Historical reports retain their
original fingerprints; refactoring does not establish a new live acceptance
result.

| Source | Main responsibility |
| --- | --- |
| [notebook_service.dart](../../poodle_server/lib/src/modules/notebook/notebook_service.dart) | Idempotent chat enqueue and job projection |
| [notebook_execution_access.dart](../../poodle_server/lib/src/modules/notebook/notebook_execution_access.dart) | Current execution authorization and selected versions |
| [notebook_ai_provider.dart](../../poodle_server/lib/src/modules/notebook/notebook_ai_provider.dart) | Embedding and structured generation contracts/adapters |
| [notebook_rag_primitives.dart](../../poodle_server/lib/src/modules/notebook/notebook_rag_primitives.dart) | Rank fusion and citation-ID validation |
| [notebook_rag_agent.dart](../../poodle_worker/lib/src/jobs/notebook_rag_agent.dart) | Public agent API and bounded application workflow |
| [protocol.dart](../../poodle_worker/lib/src/jobs/notebook_rag/protocol.dart) | Exact prompts/schemas, typed decisions, query validation and refusal text |
| [evidence.dart](../../poodle_worker/lib/src/jobs/notebook_rag/evidence.dart) | Bounded round-robin evidence merge and validation |
| [model_client.dart](../../poodle_worker/lib/src/jobs/notebook_rag/model_client.dart) | Provider capability selection and payload/usage validation |
| [execution.dart](../../poodle_worker/lib/src/jobs/notebook_rag/execution.dart) | Deadline, timing and per-attempt usage totals |
| [limits.dart](../../poodle_worker/lib/src/jobs/notebook_rag/limits.dart) | Bounds shared by protocol, providers and reservation |
| [notebook_pricing.dart](../../poodle_worker/lib/src/jobs/notebook_pricing.dart) | Shared token pricing and conservative RAG reservation |
| [chat_worker.dart](../../poodle_worker/lib/src/jobs/chat_worker.dart) | Authorized SQL retrieval and transactional completion |
| [notebook_budget.dart](../../poodle_worker/lib/src/jobs/notebook_budget.dart) | Reservation and settlement |
| [ingestion_worker.dart](../../poodle_worker/lib/src/jobs/ingestion_worker.dart) | Shared claim/lease/retry lifecycle |
| [live_notebook_repository.dart](../../poodle_flutter/lib/data/repositories/live_notebook_repository.dart) | Flutter API mapping, history and passage access |
| [notebook_rag_agent_test.dart](../../poodle_worker/test/unit/notebook_rag_agent_test.dart) | Agent behavior and limits |
| [chat_worker_test.dart](../../poodle_worker/test/integration/chat_worker_test.dart) | Database/security regressions and opt-in comparison |
| [evaluate_agentic_rag.dart](../../poodle_worker/tool/evaluate_agentic_rag.dart) | Controlled baseline/control/candidate evaluation |
