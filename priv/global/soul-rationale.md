# Global soul — rationale

Companion to `soul.md`, not part of it: the reasoning behind base-prompt instructions, kept out
of the prompt every actor consumes so it stays short and prescriptive. For self-improvement
actors revising the soul, auditors investigating a soul-related gap or complaint, the
orchestrator, or anyone resolving a dispute about what a rule means or why it exists. Not
injected into any actor's context automatically — read on demand.

One entry per rule whose reasoning isn't self-evident from the instruction alone. When an
amendment adds or changes such a rule, add or update its entry here.

## The action is written candidates, thought, tool, params (Protocol)

**The rule:** every step is `{"candidates": […], "thought": …, "tool": …, "params": …}`. First the
two or three moves that look like they fit this step — named as candidates, not a commitment,
with the statement that another tool may fit better if the task does not match them — then the
thought that weighs them against what the job already holds, then the tool, from the pool or
outside it. `Crane.LlmPrompt` shows the history's earlier turns as thought, tool, params (never
with a pool), and the strict action schema (`action_schema/0`, escalated planner calls only) is
thought, tool, params.

**Why not tool first.** A model writes its reply left to right. With `"tool"` first, the tool and
its params are already written when the first word of the thought is produced: the thought can
explain the action, it cannot choose it. In the prototype's measurements, the tool-first order
re-issued reads the job already held, and more often closed with claims of effects the job's
record did not hold.

**Why not the thought first and nothing else.** It fixes the re-reads, but closes fewer finished
jobs: written first, the thought tends to plan a next action instead of asking whether the job is
already done.

**Why candidates first.** Naming the options before reasoning puts `done` on the page as one of
them whenever it fits, and the thought then weighs it. Measured against both other orders, this
one kept the closes, avoided the re-reads, and did not stop jobs early more often.

**What was considered and not adopted.** An extra sentence telling the model to close when its
reads answer the task did not help. Showing earlier turns with a pool made things worse, which is
why the history never shows one.

**What it costs.** Somewhat more output and prompt tokens per step. A model that skips the pool
falls back to thought, tool, params — the thought-first order — so the worst case is no worse
than that.

**What it does not fix.** Re-fetching a live list "to confirm current state", a step deep inside
a run of identical calls, and an optional notification offered before the close. Those belong to
the record line, the repeat guard and the report check.

**Counter-argument considered.** A reply cut off by the token limit now loses the tool, not the
thought. Replies are short against the limit, and the parser needs the whole object either way.

## "Each a persistent identity, activated per job" (How this system works)

**The rule:** the opening describes actors as persistent identities (soul.md) activated per job,
not as isolated processes.

**Why.** It is the accurate description, and every actor reads it about itself. There is no
per-actor OTP process: an actor is a soul plus a transient per-job worker, with its state in
files and ETS — the virtual-actor pattern, not a process-per-actor model. A false
self-description is a grounding error built into every prompt.

## "Do not promise future action in place of acting" (Signaling)

**The rule:** "Do not promise future action ('I will...', 'I'll make sure to...') in place of
acting. If you can act this turn, act, then report what happened. If you cannot, say so and
report what you actually checked or did instead."

**Why.** A promise-shaped reply reports nothing that actually happened, and worse, it tends to
discharge the instruction without carrying it out. Once something reads as handled — to the actor
itself, to whoever grades it, to a later turn recalling it — the pressure that would have driven
real follow-through is gone. The thing promised becomes LESS likely to happen afterwards, not
more. The verification gate can catch such a reply after the fact (no tool call, no receipt);
this rule keeps the actor from producing that shape in the first place.

**Relationship to "nothing runs after done".** Same section, adjacent but distinct failure modes:
that rule covers an actor that already acted, wrongly promising to keep working or follow up
LATER. This rule covers an actor that has NOT acted, substituting a promise TO act for acting,
within the same turn.

**Known limit.** Some chat-reply paths cap an actor to one step. The rule's own escape valve ("if
you cannot, say so and report what you actually checked or did instead") is meant to cover them,
but whether a one-step actor can check or do anything substantive before replying is an open
question; the rule may need channel-specific framing.

**Placement.** Global soul, every actor, not only the chat persona: crane is meant to work as one
entity with an organisational, parliamentary nature, not as a collection of individuals receiving
separately patched instructions, and any actor can produce a promise-shaped reply.

## Address a delegate in second or third person (Delegation phrasing)

**The rule:** a delegated goal addresses the delegate ("you should…") or describes it by role or
id ("the delegate should…"), never in the first person as the delegator's own plan.

**Why.** The same statement is read differently depending on who it grammatically addresses.
Recasting an otherwise identical text from second person to third person has been observed to
flip a classifier's reading of it, and an actor reading a first-person goal can take it as
someone else's narration rather than its own instruction. Choosing the person deliberately, and
keeping it consistent within one delegation, removes that ambiguity.
