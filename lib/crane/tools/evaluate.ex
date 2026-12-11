# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Evaluate do
  @moduledoc """
  Runs a quality evaluation of an artifact by a specialist actor found through the expertise
  directory. It builds a scoring prompt from the evaluator's declared profile, asks a language
  model for a JSON score, assessment and suggestions, and records the outcome against that
  evaluator's credibility for the domain. When an image is supplied, the evaluator must
  declare vision capability and the image's pixels are sent to a vision model; if the image
  cannot be viewed, no score is produced.
  - execute/1 routes the domain through the expertise directory and returns a not-found error
    when a declared evaluator is not active or idle.
  - Required params are artifact and domain. Image, criteria and from_actor are optional.
  - Artifact text is truncated to 4096 characters before scoring. Scores are clamped to the
    range 0.0 to 1.0.
  - An unparseable model response is returned with a score of -1.0 and recorded as a partial
    outcome.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:llm_routed, :registry_read, :eventlog_append],
      locks: [
        [
          when: %{"image" => :any},
          reach: [:filesystem_read, :vendor_egress, :network_egress],
          key: ["image"],
          note:
            "reads the named image file and sends its pixels to whichever vision model " <>
              "Crane.Vision finds available (local llamacpp instance or the metered vendor " <>
              "chain); admitted by the vision:verify privilege at the call itself"
        ]
      ],
      note:
        "LLM-scored evaluation feeding record_outcome/3 credibility; with `image`, sends that " <>
          "file's pixels to an available vision model when the evaluator declares vision"
    )
  end

  alias Crane.ExpertiseDirectoryServer
  require Logger

  @eval_max_tokens 400
  @vision_eval_max_tokens 1_500
  @eval_temperature 0.3

  @impl true
  def describe do
    %{
      name: "evaluate",
      capabilities: ["evaluation", "scoring", "quality-assessment", "artifact-review"],
      description:
        "Request evaluation of an artifact by a specialist actor. Routes to the best evaluator.",
      params: [
        %{
          name: "artifact",
          type: "string",
          required: true,
          description: "the text/content to evaluate",
          default: nil
        },
        %{
          name: "image",
          type: "string",
          required: false,
          description: "image file to LOOK at (its pixels, never its name)",
          default: nil
        },
        %{
          name: "domain",
          type: "string",
          required: true,
          description:
            "a declared evaluator capability, e.g. 'quality-assessment'; 'image-evaluation' with image",
          default: nil
        },
        %{
          name: "criteria",
          type: "string",
          required: false,
          description: "specific evaluation criteria or question",
          default: nil
        },
        %{
          name: "from_actor",
          type: "string",
          required: false,
          description: "requesting actor ID (for neighborhood routing)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "artifact" => artifact, "domain" => domain} = params)
      when is_binary(artifact) and is_binary(domain) do
    if String.trim(artifact) == "" or String.trim(domain) == "" do
      {:error, :schema, "artifact and domain cannot be empty"}
    else
      from = Map.get(params, "from_actor")
      criteria = Map.get(params, "criteria")
      image = Map.get(params, "image")
      route_opts = if from, do: [from: from, intent: "evaluate"], else: []

      case ExpertiseDirectoryServer.route(domain, route_opts) do
        {:not_found} ->
          case ExpertiseDirectoryServer.unroutable_holders(domain) do
            [] ->
              {:error, :not_found,
               "no evaluator found for domain '#{domain}'" <> declared_domains_hint(domain)}

            holders ->
              named = Enum.map_join(holders, ", ", &"#{&1.id} (status: #{&1.status})")

              {:error, :not_found,
               "no evaluator available for domain '#{domain}'. It IS declared — by #{named} — " <>
                 "but routing only reaches actors in 'active' or 'idle' status, so none of " <>
                 "them can be given this work. Retrying, rephrasing the capability, or " <>
                 "delegating it will fail identically. This capability is declared but " <>
                 "unstaffed: report it as unavailable (report_gap records it) rather than " <>
                 "treating the named actor as the one doing the work."}
          end

        {via, evaluator_id} when via in [:connection, :neighborhood, :directory] ->
          if is_binary(from) and from != "" do
            ExpertiseDirectoryServer.record_interaction(from, evaluator_id)
          end

          run_evaluation(job_id, evaluator_id, via, artifact, domain, criteria, image)
      end
    end
  end

  def execute(%{"artifact" => _, "domain" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(params) do
    params = if is_map(params), do: params, else: %{}
    missing = for k <- ["artifact", "domain"], not is_binary(Map.get(params, k)), do: k
    {:error, :schema, what_is_missing(missing, params)}
  end

  defp what_is_missing(["artifact"], params) do
    base = "missing required param 'artifact' (a string: the text to evaluate)"

    if Enum.any?(["image", "image_path"], &Map.has_key?(params, &1)) do
      base <>
        ". A picture goes in 'image' and the call still needs 'artifact': one line saying what the " <>
        "picture is, which the evaluator reads beside it"
    else
      base
    end
  end

  defp what_is_missing(["domain"], _params),
    do: "missing required param 'domain' (a string: a declared evaluator capability)"

  defp what_is_missing(_which, _params), do: "missing required params 'artifact' and 'domain'"
  @declared_domains_cap 60
  defp declared_domains_hint(domain) do
    case ExpertiseDirectoryServer.routable_agent_capabilities() do
      [] ->
        " — `#{domain}` is not a registered capability. No acting agent declares any capability right now."

      caps ->
        Crane.Naming.hint(domain, Enum.take(caps, @declared_domains_cap),
          kind: :capability,
          prefix_length: String.length("no evaluator found for domain '#{domain}'"),
          extra:
            "Retry with a capability an acting agent declares, or proceed without evaluation."
        )
    end
  rescue
    e ->
      Crane.FailSoft.record("evaluate.declared_domains_hint", e)
      ""
  catch
    :exit, reason ->
      Crane.FailSoft.record("evaluate.declared_domains_hint", {:exit, reason})
      ""
  end

  defp run_evaluation(job_id, evaluator_id, via, artifact, domain, criteria, image) do
    soul = ExpertiseDirectoryServer.get_soul(evaluator_id)
    cred = ExpertiseDirectoryServer.get_all_credibility(evaluator_id)

    case vision_route(evaluator_id, soul, artifact, image) do
      {:vision, path} ->
        vision_messages =
          build_eval_messages(
            evaluator_id,
            soul,
            "The image #{Path.basename(path)} is attached to this message. Judge the image " <>
              "itself, not its filename.",
            domain,
            criteria
          )

        run_vision_evaluation(
          job_id,
          evaluator_id,
          via,
          soul,
          path,
          domain,
          cred,
          vision_messages
        )

      {:error, reason} ->
        {:error, :execution, reason}

      :text ->
        messages = build_eval_messages(evaluator_id, soul, artifact, domain, criteria)
        run_text_evaluation(job_id, evaluator_id, via, domain, cred, messages)
    end
  end

  defp vision_route(evaluator_id, soul, artifact, image) do
    cond do
      is_binary(image) and String.trim(image) != "" ->
        cond do
          not vision_capable?(soul) ->
            {:error,
             "#{evaluator_id} does not declare vision, so it cannot be shown " <>
               "#{Path.basename(image)} — route the image to an evaluator that declares " <>
               "'image-evaluation' or 'vision'"}

          true ->
            case Crane.Vision.classify_artifact(image) do
              {:ok, path} ->
                {:vision, path}

              {:missing, path} ->
                {:error, "'#{path}' does not exist, so there is nothing to look at"}

              :not_an_image ->
                {:error,
                 "'image' must name an image file (#{Enum.join(Crane.Vision.image_extensions(), ", ")}); " <>
                   "got #{inspect(image)}"}
            end
        end

      vision_capable?(soul) and match?({:ok, _}, Crane.Vision.classify_artifact(artifact)) ->
        {:error,
         "#{evaluator_id} evaluates images and '#{String.trim(artifact)}' is one — pass it as " <>
           "the 'image' param so its pixels are actually looked at. Scoring the path as text " <>
           "would produce a judgment of a filename, not of the picture"}

      true ->
        :text
    end
  end

  defp vision_capable?(soul) when is_map(soul) do
    soul
    |> get_in_soul(:capabilities, [])
    |> Enum.map(&to_string/1)
    |> Enum.any?(&(&1 in ["vision", "image-evaluation", "visual-quality-assessment"]))
  end

  defp vision_capable?(_), do: false

  defp run_vision_evaluation(job_id, evaluator_id, via, soul, path, domain, cred, messages) do
    prefer = get_in_soul(soul, :model_profile, nil)

    see_opts = [
      job_id: job_id,
      prefer: prefer,
      messages: messages,
      max_tokens: @vision_eval_max_tokens,
      temperature: @eval_temperature,
      site: "evaluate.#{evaluator_id}"
    ]

    case Crane.Vision.see(path, "", see_opts) do
      {:ok, %{text: response, profile: profile, model: model}} ->
        Crane.EventLog.append("job:#{job_id}", "vision_evaluation", %{
          evaluator_id: evaluator_id,
          domain: domain,
          path: path,
          profile: profile,
          model: model
        })

        finish_evaluation(response, evaluator_id, via, domain, cred, %{
          saw_image: path,
          served_by: model,
          model_profile: profile
        })

      {:error, reason} ->
        ExpertiseDirectoryServer.record_outcome(evaluator_id, domain, :failure)

        {:error, :execution,
         "#{evaluator_id} could not look at #{path}: #{inspect(reason)} — no evaluation was " <>
           "produced (an image evaluator never scores an image it did not see)"}
    end
  end

  defp run_text_evaluation(job_id, evaluator_id, via, domain, cred, messages) do
    opts = %{
      max_tokens: @eval_max_tokens,
      temperature: @eval_temperature,
      timeout_ms: 90_000
    }

    case Crane.ToolCompletion.chat(job_id, messages, opts, purpose: :evaluate) do
      {:ok, %{content: response, route: route, model: model}} ->
        finish_evaluation(response, evaluator_id, via, domain, cred, %{
          served_by: model,
          route: route
        })

      {:error, {:llm_budget, reason}} ->
        {:error, :execution, "LLM circuit breaker: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, :timeout,
         "evaluation LLM call failed: #{inspect(reason)} — #{evaluator_id} was not consulted " <>
           "and no evaluation was produced"}
    end
  end

  defp finish_evaluation(response, evaluator_id, via, domain, cred, extra) do
    evaluation = parse_evaluation(response)
    outcome = if evaluation.score >= 0, do: :success, else: :partial
    ExpertiseDirectoryServer.record_outcome(evaluator_id, domain, outcome)

    {:ok,
     Map.merge(
       %{
         evaluator_id: evaluator_id,
         routed_via: via,
         domain: domain,
         score: evaluation.score,
         assessment: evaluation.assessment,
         suggestions: evaluation.suggestions,
         credibility: Map.get(cred, domain, :unscored)
       },
       extra
     )}
  end

  @doc false
  def build_eval_messages(evaluator_id, soul, artifact, domain, criteria) do
    soul_desc =
      if soul do
        type = get_in_soul(soul, :type, "evaluator")
        caps = get_in_soul(soul, :capabilities, []) |> Enum.join(", ")
        "You are #{evaluator_id} (#{type}). Your capabilities: #{caps}."
      else
        "You are #{evaluator_id}, an evaluation specialist."
      end

    criteria_line =
      case criteria_text(criteria) do
        "" -> ""
        text -> "\nSpecific criteria: #{text}"
      end

    system_content = """
    #{soul_desc}
    Evaluate the following artifact for the domain "#{domain}".#{criteria_line}

    Respond in this exact JSON format:
    {"score": <float 0.0-1.0>, "assessment": "<1-2 sentence evaluation>", "suggestions": "<specific improvements or empty string>"}
    """

    user_content = "Artifact to evaluate:\n\n" <> String.slice(artifact, 0, 4096)

    [
      %{role: "system", content: Crane.LlmPrompt.neutralised_content(system_content)},
      %{role: "user", content: Crane.LlmPrompt.neutralised_content(user_content)}
    ]
  end

  defp criteria_text(criteria) when is_binary(criteria),
    do: if(String.trim(criteria) == "", do: "", else: criteria)

  defp criteria_text(criteria) when is_list(criteria) do
    if Enum.all?(criteria, &is_binary/1) do
      criteria |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.join(", ")
    else
      ""
    end
  end

  defp criteria_text(_), do: ""

  defp parse_evaluation(response) do
    case Jason.decode(unfence(response)) do
      {:ok, %{"score" => score, "assessment" => assessment} = parsed} ->
        %{
          score: normalize_score(score),
          assessment: assessment,
          suggestions: Map.get(parsed, "suggestions", "")
        }

      _ ->
        %{
          score: -1.0,
          assessment: String.slice(String.trim(response), 0, 500),
          suggestions: ""
        }
    end
  end

  defp unfence(response) do
    trimmed = String.trim(response)

    case Regex.run(~r/\A```(?:json)?\s*\n(.*)\n```\z/s, trimmed) do
      [_, inner] -> String.trim(inner)
      nil -> trimmed
    end
  end

  defp normalize_score(score) when is_number(score), do: max(0.0, min(1.0, score / 1))
  defp normalize_score(_), do: -1.0

  defp get_in_soul(soul, key, default) when is_map(soul) do
    Map.get(soul, key, Map.get(soul, Atom.to_string(key), default))
  end

  defp get_in_soul(_, _, default), do: default
end
