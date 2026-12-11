Read first (none of these change anything):

- `./crane doctor` — checks the install and its services.
- `./crane logs` — the service logs; read the last minutes before the trouble began.
- `GET /health` — the `degraded` list is the field that discriminates; `status` stays "ok" while HTTP answers.
- `GET /jobs` (running), `GET /jobs/awaiting-petitions` (parked on a permission ask), `GET /jobs/<id>/events`.
- `GET /governance/pipelines`, `GET /board`.
- Console: `bin/crane rpc 'IO.inspect(Crane.AuditGate.status())'`, `Crane.VendorBudget.status()`, `Crane.Auditor.status()`, `Crane.Auditor.Freeze.status()`.
- Store, when the node is down: `psql` on the `eventstore.events` table; one job's history is the stream `job:<id>`.

Levers (each one is an existing door with its own guard; say why when you use it, the reason is recorded):

- A job parked on a permission ask it no longer needs: `POST /jobs/<id>/await/release` with a JSON body `{"by": "...", "reason": "..."}`. A reason is required.
- A job that must stop: console `Crane.JobQueue.kill_job(job_id, killer_role, reason)`.
- An audit hold (jobs held behind a correction that is refuted or stale): console `Crane.AuditGate.release_correlations("who: why")`. Cascade holds release themselves after 30 minutes; check `Crane.AuditGate.status()` first.
- A runaway audit: console `Crane.Auditor.abort(audit_id, operator, reason)` and `Crane.Auditor.Freeze.release(warrant, reason)`. Operator only.
- Every model-provider call refused by the call-rate breaker (`disarmed`, `:expired`): console `Crane.VendorBudget.maybe_autoarm(:session_start)`. A billing refusal (`insufficient_credits`) is not this: it needs the account topped up.
- The model backend switch: `POST /routing/mode` with `{"mode": "local_only" | "remote_only" | "both" | "clear"}`.
- The services themselves (process limit reached, node will not answer): `./crane down && ./crane up`. In-memory state dies with the node, so take this dump first. If the node will not boot at all, run this same command in a one-off container of the same image with the same environment: it needs no running node.

What is deliberately not here: anything that reads a secret, changes the firewall or mounts, or edits governance state directly in the store. Those are not recovery levers.
