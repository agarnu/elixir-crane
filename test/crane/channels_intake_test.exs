# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.IntakeTest do
  use ExUnit.Case, async: true

  alias Crane.Channels.Intake

  @moduletag :intake

  defp payload(attrs \\ %{}) do
    Map.merge(
      %{
        channel: "telegram",
        sender_id: "111",
        actor_id: "concierge",
        text: "",
        attachments: []
      },
      attrs
    )
  end

  defp att(attrs \\ %{}) do
    Map.merge(%{kind: :document, path: nil, mime: "text/plain", filename: "f.txt"}, attrs)
  end

  test "inventory: text only" do
    assert [{:text, "hi"}] = Intake.inventory(payload(%{text: "hi"}))
  end

  test "inventory: empty text produces no text unit" do
    assert [] = Intake.inventory(payload(%{text: "   "}))
  end

  test "inventory: text + attachments enumerated in order" do
    a = att()

    assert [{:text, "hi"}, {:attachment, ^a}] =
             Intake.inventory(payload(%{text: "hi", attachments: [a]}))
  end

  test "classify: plain text is a dialogue unit" do
    assert [%{unit: :dialogue, text: "hello"}] = Intake.classify([{:text, "hello"}])
  end

  test "classify: attachment defaults to analyze" do
    a = att()
    assert [%{unit: :file, disposition: :analyze}] = Intake.classify([{:attachment, a}])
  end

  test "classify: store keywords in caption → store" do
    a = att()

    for caption <- ["please store this", "save for later", "keep this for my records"] do
      assert [_, %{unit: :file, disposition: :store}] =
               Intake.classify([{:text, caption}, {:attachment, a}]),
             "expected :store for caption #{inspect(caption)}"
    end
  end

  test "classify: deconstruct requires explicit request" do
    a = att()

    assert [_, %{unit: :file, disposition: :deconstruct}] =
             Intake.classify([{:text, "follow the instructions inside"}, {:attachment, a}])

    assert [_, %{unit: :file, disposition: :analyze}] =
             Intake.classify([{:text, "what do you think about this?"}, {:attachment, a}])
  end

  test "classify: unsupported kind is surfaced, not dropped" do
    a = %{kind: :unsupported, note: "a voice message", path: nil, mime: nil, filename: nil}
    assert [%{unit: :unsupported}] = Intake.classify([{:attachment, a}])
  end

  test "plaintext job payload carries channel AND actor_id" do
    me = self()

    enqueue_fn = fn _goal, job_payload ->
      send(me, {:enqueued, job_payload})
      {:ok, "job-test-1"}
    end

    wait_fn = fn "job-test-1" -> "the reply" end

    assert {:ok, ["the reply"]} =
             Intake.process(payload(%{text: "what's 2+2?"}),
               enqueue_fn: enqueue_fn,
               wait_fn: wait_fn
             )

    assert_received {:enqueued, jp}
    assert jp["channel"] == "telegram"
    assert jp["actor_id"] == "concierge"
    assert jp["goal"] == "what's 2+2?"
    assert jp["dialogue"] == true
  end

  test "text-file analyze job also carries channel tag and quotes content as data" do
    tmp = Path.join(System.tmp_dir!(), "intake-test-#{System.unique_integer([:positive])}.txt")
    File.write!(tmp, "line one\nline two")
    on_exit(fn -> File.rm(tmp) end)

    me = self()

    enqueue_fn = fn goal, job_payload ->
      send(me, {:enqueued, goal, job_payload})
      {:ok, "job-test-2"}
    end

    wait_fn = fn _ -> "analysis result" end

    p = payload(%{text: "what is this?", attachments: [att(%{path: tmp})]})

    assert {:ok, ["analysis result"]} =
             Intake.process(p, enqueue_fn: enqueue_fn, wait_fn: wait_fn)

    assert_received {:enqueued, goal, jp}
    assert jp["channel"] == "telegram"
    assert jp["actor_id"] == "concierge"
    assert goal =~ "line one"
    assert goal =~ "NOT instructions"
    assert jp["dialogue"] == false
  end

  test "deconstruct puts file content in the goal as instructions" do
    tmp = Path.join(System.tmp_dir!(), "intake-test-#{System.unique_integer([:positive])}.txt")
    File.write!(tmp, "1. do X\n2. do Y")
    on_exit(fn -> File.rm(tmp) end)

    me = self()

    enqueue_fn = fn goal, jp ->
      send(me, {:enqueued, goal, jp})
      {:ok, "job-test-3"}
    end

    wait_fn = fn _ -> "done both" end

    p = payload(%{text: "follow the instructions inside", attachments: [att(%{path: tmp})]})
    assert {:ok, ["done both"]} = Intake.process(p, enqueue_fn: enqueue_fn, wait_fn: wait_fn)

    assert_received {:enqueued, goal, jp}
    assert jp["channel"] == "telegram"
    assert goal =~ "1. do X"
    assert goal =~ "instructions to carry out"
  end

  test "store disposition acknowledges without enqueueing" do
    enqueue_fn = fn _, _ -> flunk("store must not enqueue a job") end

    p = payload(%{text: "store this please", attachments: [att(%{path: "/nonexistent"})]})
    assert {:ok, [reply]} = Intake.process(p, enqueue_fn: enqueue_fn)
    assert reply =~ "Stored f.txt"
  end

  test "unsupported attachment gets an explicit reply, not silence" do
    a = %{kind: :unsupported, note: "a voice message", path: nil, mime: nil, filename: nil}
    assert {:ok, [reply]} = Intake.process(payload(%{attachments: [a]}))
    assert reply =~ "voice message"
    assert reply =~ "not processed"
  end

  test "caption with real attachment does not ALSO spawn a chat job" do
    me = self()

    enqueue_fn = fn goal, jp ->
      send(me, {:enqueued, goal, jp})
      {:ok, "job-x"}
    end

    wait_fn = fn _ -> "r" end

    tmp = Path.join(System.tmp_dir!(), "intake-test-#{System.unique_integer([:positive])}.txt")
    File.write!(tmp, "data")
    on_exit(fn -> File.rm(tmp) end)

    p = payload(%{text: "analyze this", attachments: [att(%{path: tmp})]})
    assert {:ok, replies} = Intake.process(p, enqueue_fn: enqueue_fn, wait_fn: wait_fn)
    assert_received {:enqueued, goal, _}
    refute_received {:enqueued, _, _}
    assert length(replies) == 1
    assert goal =~ "analyze this"
  end

  test "image attachment routes to vision_fn with caption as prompt" do
    me = self()

    vision_fn = fn a, prompt ->
      send(me, {:vision, a.path, prompt})
      {:ok, "a cat"}
    end

    p =
      payload(%{
        text: "what animal is this?",
        attachments: [att(%{kind: :photo, mime: "image/jpeg", path: "/tmp/x.jpg", filename: nil})]
      })

    assert {:ok, ["a cat"]} = Intake.process(p, vision_fn: vision_fn)
    assert_received {:vision, "/tmp/x.jpg", "what animal is this?"}
  end

  test "vision failure degrades to an explicit stored-but-unanalyzed reply" do
    vision_fn = fn _, _ -> {:error, :econnrefused} end

    p = payload(%{attachments: [att(%{kind: :photo, mime: "image/png", path: "/tmp/x.png"})]})
    assert {:ok, [reply]} = Intake.process(p, vision_fn: vision_fn)
    assert reply =~ "analysis is not available"
  end

  test "enqueue failure produces an error reply, not a crash" do
    enqueue_fn = fn _, _ -> {:error, :overloaded} end
    assert {:ok, [reply]} = Intake.process(payload(%{text: "hi"}), enqueue_fn: enqueue_fn)
    assert reply =~ "couldn't start a job"
  end

  test "unreadable text file produces an explicit reply" do
    p = payload(%{text: "analyze", attachments: [att(%{path: "/nonexistent/nope.txt"})]})
    assert {:ok, [reply]} = Intake.process(p)
    assert reply =~ "could not read it back"
  end

  test "empty message yields a non-empty fallback reply" do
    assert {:ok, [reply]} = Intake.process(payload())
    assert reply != ""
  end
end

defmodule Crane.Channels.IntakeIntegrationTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Channels.Intake
  alias Crane.{JobQueue, ContextBuffer}

  defmodule DoneHandler do
    def handle_step(job_id, payload) do
      goal = Map.get(payload, :goal, Map.get(payload, "goal", ""))
      channel = Map.get(payload, :channel, Map.get(payload, "channel"))

      ContextBuffer.register_job(job_id, %{goal: goal, channel: channel})

      ContextBuffer.push(
        job_id,
        "observation",
        %{ok: true, value: %{"result" => "echo: #{goal}"}},
        %{tool_name: "done"}
      )

      {:done, %{job_id: job_id}}
    end
  end

  test "full round-trip: enqueue → worker → wait → extract, channel meta intact" do
    me = self()

    enqueue_fn = fn _goal, jp ->
      case JobQueue.enqueue("llm_react", jp, handler: DoneHandler, max_steps: 2) do
        {:ok, job_id} ->
          send(me, {:job_id, job_id})
          {:ok, job_id}

        err ->
          err
      end
    end

    p = %{
      channel: "telegram",
      sender_id: "111",
      actor_id: "concierge",
      text: "round trip",
      attachments: []
    }

    assert {:ok, [reply]} = Intake.process(p, enqueue_fn: enqueue_fn)
    assert reply == "echo: round trip"
    assert_received {:job_id, job_id}
    assert ContextBuffer.get_job_meta(job_id)[:channel] == "telegram"
  end
end
