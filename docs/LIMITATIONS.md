# Limitations

What this version does not do, does not prove, or does badly. Written to be read before you
decide to use it, and to be checked against: if you find a limit that is not here, that is a bug
in this document.

## Maturity

- **One deployment stands behind it.** The system this was derived from ran privately for one
  operator on one machine for about five months. Its event record is the evidence for the claims
  made in these documents, and nobody outside that deployment has reproduced them.
- **The derivation is new.** This tree was produced by removing what was specific to that
  deployment (domain subsystems tied to that deployment's services and hardware, a persona
  plane, vendor specifics) and by
  replacing its fixed names with roles and configuration. About a third of the original code is
  gone. The removal was checked by compiling without dangling references, by booting, by
  running the original test suite against it and reading the failures, and by an end-to-end
  install with a real model. It has not been checked by months of use.
- **Published tests are a subset.** The original suite, about 13,000 tests, replays private
  operational records in many places and is not published. What ships is smaller. Expect
  regressions that the published tests do not catch.
- **Comments are gone on purpose.** The original comments told the history of one deployment.
  They were stripped; module documentation was regenerated from the code by a model and is
  descriptive, not authoritative. Design reasoning is in `docs/`. When in doubt, read the code.

## Design limits

- **One node.** No clustering, no failover, no horizontal scaling, although the runtime could
  support them.
- **One operator.** There is one owner per install. A second principal (the "engineer") can be
  given a token; there is no multi-user or multi-tenant separation beyond that.
- **No web interface.** A command line and an HTTP API on the loopback interface.
- **No native tool calling, no streaming.** The reasoning loop asks the model for one JSON
  object per step and parses it. Any chat model can be used; models that do not hold that format
  reliably fail more often. Replies arrive whole.
- **It costs more calls per task than a single-agent loop.** Report checks, votes and audits
  are model calls. This is the price of the design, not a tuning problem. Each reasoning step
  sent about 18,000 prompt tokens in the install test, because the tool catalogue and the shared
  documents are in every step.
- **Small local models are a stretch.** The loop needs a model that follows a strict output
  format over a long context. The setup wizard probes for it and says when a model fails.
- **Lessons are stored, not proven to teach.** After each job a lesson is extracted and later
  shown to related jobs. In the original system's measurements, showing lesson text in a prompt
  did not measurably change behaviour; what changed behaviour was changing a tool or a runtime
  step. The storage and recall ship; the claim "actors learn from lessons" is not made.

## Self-evolution

- **The evidence is one trial.** The loop (a need, who is asked, a door, the ledger) ran end to
  end in the original system for one night on a copy of its live state, after an adversarial
  review. Three doors ran with real models: publishing a script after a peer vote, an actor
  writing itself a role note, and closing a need with evidence. They are on by default.
- **Four doors were exercised by tests only**: edits to actor documents, forms, actor-run
  experiments, and code. The first three ship record-only by default; the code door is
  record-only in every configuration, because applying a code change needs a build and a human
  merge that this version does not automate.
- **A session cut by a restart is not resumed.** It is recorded as stopped.
- **No readback has come due.** Each self-change schedules a later check of its effect; in the
  original system none had reached its date when this version was cut.
- **Workshops are staffed by chance at first.** Until actors have a history together, members
  are drawn at random.
- **No new actors are created automatically**, and nothing researches outside the system.
- **An indirect path for outside text remains**: an internal actor that reads the stored record
  of a job started from an open channel reads that job's words. Changes it then proposes still
  pass their door.

## Governance

- **The operator's console has gaps.** A job the system started itself (it has no principal
  channel) cannot petition the operator for a permission; with no engineer configured such a
  petition is refused at once, and the small-roster escalation that would widen the electorate is
  skipped when the arbiter is the operator. A privilege grant that awaits the operator's
  ratification has no HTTP route yet. The console takes no attachments. Board items created for
  operator tasks stay `pending` on the board after the job is done.
- **A small model often does not ask for a permission.** When a job meets a locked tool, the
  gate tells it what it may do: request a mandate, or say that the tool is unavailable and
  finish. In the install test with a small workhorse model the job requested the mandate in 2 of
  5 plain tries; in the other 3 it reported that a mandate was needed and stopped. When the
  request itself said "if the tool is locked, request the mandate and wait", it did so in 2 of 2.
  Say it in the request, or use a stronger workhorse.
- **The operator's lists are capped.** `GET /operator/pending` cuts each list at 200 entries. An
  outbox keeps at most 500 messages per principal and cuts a message's text at 8,000 characters;
  only acknowledged messages are dropped, so an outbox that nobody reads grows past its bound and
  logs an error. A finished job's answer is cut at 60,000 characters, and a reason on a decision
  at 2,000.
- **`POST /tasks` is closed on an installed node.** It needs a token variable the installer does
  not set. The operator's own route is used instead.

- **Seats can all be one model.** With a single configured model, voters and the three audit
  seats are that model. Independence then comes only from their different documents and
  evidence. Reports say when diversity is degraded.
- **Not built:** groups that switch between modes of coordination, constitutional rights,
  panels drawn by lot, a ledger only votes can write, a stop-everything switch. The strongest
  stop is the audit committee's pause, which lasts two hours and fails open if its table cannot
  be read.
- **Several guards only record.** The guards that would escalate when an actor stops a job,
  overrides a vote or grants a privilege write what they would have done and do nothing.

## Capabilities that are absent

- No web browsing or fetch tool. Research means reading your documents and the system's own
  record.
- No MCP client: crane can expose its tools as an MCP server, and cannot yet use tools from an
  external MCP server.
- No "bring your project" flow: no project record, no document ingestion beyond a reader over a
  documentation directory.
- No media generation and no document-layout extraction.
- New tools and channels are compiled code. What can be added at runtime without a rebuild:
  scripts (after a vote), actor documents, role notes, data tables.

## Install and operations

- **`./crane up` and `compose.yaml` were not run as written for this release.** The
  verification environment had no compose provider and could not bind-mount a checkout. The same
  three containers were started by hand with the same images, flags and generated files (named
  volumes in place of the bind mounts), and each launcher command was run on its own. The first
  literal `./crane up` on a new machine will be the first.
- **Smoke-tested only** (boot, token separation, one request each): the engineer channel and
  the MCP server.
- **Not exercised:** Docker (the files are written for both runtimes; only rootless podman was
  used), the chat-bot channel, and a local model server.
- **Limits of the configuration.** At most 32 providers; a model id has at most 200 characters.
  A configuration file the node cannot read or validate stops the boot.
- **Events can be lost in a long database outage.** While Postgres is unreachable the node buffers
  at most 1,000 events in a file and drops the oldest when the buffer is full. State is rebuilt
  from a bounded window of recent events, not from all of them.
- **`/health` stays `ok` while the database is down.** Only its `event_log.durable_count_24h`
  field turns null. `./crane doctor` reads that field (check `store`); a monitor that reads only
  `status` will not notice.
- **The gateway's daily call cap resets when the gateway restarts** and counts calls, not cost.
- **A node with no database credential runs with no store.** There is no default password.

- **Linux containers.** Developed and tested with rootless podman on Linux. The code sandbox
  needs a kernel with Landlock; without it, sandboxed code execution is refused unless you set
  `sandbox.require_fence: false`, which runs it unfenced and marks every result.
- **The operator console and the install tooling are the newest code in the tree.**
- **The chat-bot adapter is experimental** and needs an egress exception you add yourself.
- **No migration path from a previous version exists yet**, because there is no previous version.
- **Backups are your job.** The event store and the data volume hold everything the system
  knows.

## Security

See `docs/SECURITY-MODEL.md`. The short form: the container boundary and the gateway are the
defence; the model's behaviour is not. Do not expose the port beyond the loopback interface. Do
not give it credentials for anything you are not prepared to see it use.
