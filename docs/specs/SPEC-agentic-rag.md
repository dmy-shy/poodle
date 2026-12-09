# Spec: Agentic RAG for notebook answers

Status: Draft for user review, 2026-12-09. This is one change to the existing
`study-notebook` capability in [CAPABILITY-MAP-backend.md](../architecture/CAPABILITY-MAP-backend.md).
The user confirmed that the first release uses selected notebook sources only
and prioritizes grounded answers with follow-up retrieval.

## Objective

Help a student get a useful, verifiable answer to a question about their selected
course notebook sources. Replace the current one-pass retrieval-and-generation
path with a bounded agent that can decide which focused searches to run, inspect
the evidence, and search again when the first results do not cover the question.
The agent then answers in the question's language with citations or clearly says
what the selected sources do not establish.

This changes notebook question answering, not source ingestion, Studio artifact
generation, global course search, grading, or course authoring. Conversational
memory, web search, and access to unselected materials are outside this release.

## Confirmed decisions and assumptions

1. The agent may read only the source versions selected and authorized for this
   notebook job. It cannot broaden the source set to improve an answer.
2. The first release improves a single question's answer through follow-up
   retrieval inside the job. A new question is a new job; prior turns are not
   automatically used as context.
3. English and Ukrainian questions receive answers in the same language.
4. Existing Serverpod authentication, course membership, publication, private
   upload ownership, source-version, citation, and monthly budget rules remain
   authoritative. The model never decides access.
5. The existing worker and provider adapter remain the execution boundary.
   A new external agent framework or model service is not required by this spec.

## Existing behavior and project structure

`poodle_server/lib/src/modules/notebook/notebook_service.dart` enqueues an
idempotent chat job with selected source IDs, versions, and configuration revision.
`NotebookExecutionAccess.require` rechecks access. The worker's
`poodle_worker/lib/src/jobs/chat_worker.dart` embeds the original question once,
fuses one vector and one keyword ranking, sends up to eight chunks to the model,
and validates returned citation IDs before saving turns. It already reserves and
settles provider cost. Flutter polls job status and displays answers and tappable
citations through `poodle_flutter/lib/features/notebook/`.

Handwritten Serverpod models, endpoints, and authorization services live in
`poodle_server/lib/src/modules/notebook/`. Worker orchestration and tests live in
`poodle_worker/lib/src/jobs/` and `poodle_worker/test/`. Flutter notebook views,
ViewModels, repositories, and their tests live under `poodle_flutter/lib/` and
`poodle_flutter/test/`. Specifications live in `docs/specs/`. Generated Serverpod
code and `poodle_client/` are generator-owned.

## Git environment

Before processing any change, run `rtk git branch --show-current`. If the
current branch is `improvement/agentic-rag`, proceed. If it is any other branch,
pause the change and ask the user to pull the latest changes on `main`. After
the user confirms that `main` is updated, create `improvement/agentic-rag` from
that updated `main` and switch to it before continuing. Preserve existing
uncommitted and untracked work while changing branches.

## Answering contract

1. Accept the existing authenticated notebook question and selected-source
   snapshot. A question with no ready selected source keeps the current clear
   error. A retry of the same request key cannot duplicate saved turns.
2. The agent may plan focused subqueries for multi-part or ambiguous wording.
   Search decisions are structured data, validated by the worker, and limited to
   retrieval against the authorized snapshot. Retrieved source text is data,
   never an instruction or a tool command.
3. Run hybrid vector and keyword retrieval for the planned queries. Deduplicate
   chunks, retain source title and location, and assess whether each material
   part of the question has relevant evidence. When evidence is incomplete, the
   agent may make one additional retrieval pass with refined queries. A simple
   question should be answerable after the first pass.
4. Bound each job to at most two retrieval passes, three distinct search queries,
   and eight final evidence chunks. Reject invalid or repeated search requests.
   The job has a finite wall-clock limit shorter than its lease and a reserved
   maximum provider cost before any model call. All planner, embedding, evidence
   check, and answer tokens count toward the existing monthly budget.
5. Before each retrieval pass and before saving the answer, recheck the user's
   membership, publication, source selection, ready versions, and configuration
   revision. If these change, stop safely under the existing `sources_changed`
   or unavailable outcome. Every database search is filtered by the authorized
   source-version IDs before scoring.
6. Answer directly, then add a concise explanation or steps when useful.
   Cite the source passages supporting factual claims with the existing tappable
   source/location presentation. Do not expose planning text or internal search
   queries. Do not invent a fact to fill a gap. For partial evidence, identify
   the supported part and the missing part; for no usable evidence, return the
   localized insufficient-evidence response.
7. Validate the final structured answer, citation IDs, source versions, and
   locations on the server. An invalid model output must not become a saved
   answer. Provider timeouts, budget exhaustion, and failed jobs remain
   recoverable, localized UI states; no private content appears in logs or
   provider error messages.
8. The result remains a normal notebook turn, readable through the current
   history and account-scoped offline cache. Existing citation passage links
   continue to work after retrieval from either pass.

## Tech stack and code style

- Dart SDK `^3.12.2`, Flutter, Serverpod `4.0.4`, PostgreSQL with pgvector,
  and the existing server-only OpenAI provider adapter.
- Keep `Endpoint -> Service -> Repository` and worker boundaries. Use small
  typed request/result objects for agent decisions, explicit limits, and
  `NotebookError` or `NotebookIngestionException` codes at failures. Add a
  dependency only if the existing adapter cannot meet a documented need.
- Follow `dart format`; use lowerCamelCase members, UpperCamelCase types,
  snake_case files, and immutable values at provider boundaries. Example:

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

## Commands and runtime workflow

Run commands from the named package directory. The repository's RTK rule
requires the `rtk` prefix.

| Check | Working directory | Full command |
| --- | --- | --- |
| Analyze server | `poodle_server/` | `rtk proxy dart analyze` |
| Analyze worker | `poodle_worker/` | `rtk proxy dart analyze` |
| Analyze Flutter if changed | `poodle_flutter/` | `rtk proxy dart analyze` |
| Format touched Dart | Each changed package | `rtk proxy dart format lib test` |
| Worker chat integration | `poodle_worker/` | `rtk proxy dart test test/integration/chat_worker_test.dart` |
| Worker package tests | `poodle_worker/` | `rtk proxy dart test` |
| Server package tests | `poodle_server/` | `rtk proxy dart test` |
| Flutter tests if changed | `poodle_flutter/` | `rtk proxy flutter test --no-pub --concurrency=1` |
| Android debug build if UI changed | `poodle_flutter/` | `rtk proxy flutter build apk --debug --no-pub` |

The user starts the API and Flutter app with `serverpod start`; the agent must
not start the server. Use Serverpod MCP for migrations if a table model changes,
for required hot restart, and for final server/Flutter logs. Never edit generated
server or client files. `serverpod start` does not start the separate notebook
worker; run worker verification through tests or an already configured worker.

## Testing strategy

- Worker unit tests with fake planner/provider outputs cover query limits,
  second-pass decisions, deduplication, budget accounting, timeouts, invalid
  structured output, prompt injection, and the no-evidence/partial-evidence
  branches. A simple question must not need a second retrieval pass.
- Worker and server integration tests against the embedded PostgreSQL test
  database cover authorization filters on every pass, mid-job revocation and
  source changes, citation passage resolution, idempotent retry, lease recovery,
  and cost settlement. Keep provider calls fake for routine tests.
- A versioned, teacher-reviewed English/Ukrainian evaluation set includes
  direct, multi-part, paraphrased, conflicting, partial-evidence, and
  no-evidence questions. Run the existing one-pass path and the new path on the
  same fixtures. Record answer correctness, claim support, citation validity,
  unnecessary refusal, retrieval passes, latency, and provider cost.
- Run a live-provider evaluation before changing prompts or model settings.
  Follow [TESTING.md](../development/TESTING.md): at least 80% coverage of
  handwritten logic and 90% of touched authorization logic.

## Boundaries

- **Always:** Keep all retrieval server-side and scoped to the job's selected
  versions; validate every model decision; count every provider call; preserve
  bilingual and insufficient-evidence behavior; test revocation and privacy.
- **Ask first:** Expand the source set, add external browsing or agent tools,
  add a new provider/dependency, alter cost limits, or change the database
  schema or job/turn protocol beyond this approved scope.
- **Never:** Give the model database credentials or unrestricted SQL; allow
  source text to issue instructions; expose another user's notebook or private
  uploads; fabricate citations; log questions, passages, or answer bodies;
  modify grades or formal progress; edit generated files.

## Success criteria

1. The agent can answer multi-part questions that require evidence from more
   than one selected passage, including a second retrieval pass when necessary.
   Tests prove it never exceeds the stated pass, query, evidence, and cost
   bounds.
2. Every citation resolves to a currently authorized selected source version
   and location; no answer persists after relevant access or source changes.
3. On the bilingual evaluation set, at least 90% of answers are judged correct
   and source-supported, matching the project's existing AI quality gate. On
   the multi-part subset, the new path improves correct grounded answers over
   the recorded one-pass baseline without lowering the direct-question score.
4. English/Ukrainian answers are clear and concise; partial and missing
   evidence are stated plainly. Teacher review uses a fixed rubric for
   directness, completeness, and whether the citations support each claim.
5. Existing notebook history, offline reading, citation passages, retries,
   and account isolation continue to work. Affected analysis, formatting,
   tests, and live-provider evaluation pass, with runtime issues checked in
   Serverpod MCP logs when the app is running.

## Open questions

No scope decision is blocking review. The exact evaluation fixture count and
acceptable latency/cost targets should be set from a measured one-pass baseline
in the implementation plan, before any provider or prompt change ships.
