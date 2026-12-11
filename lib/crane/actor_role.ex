# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ActorRole do
  @moduledoc """
  Owns role documents: markdown files with frontmatter that describe what an actor does, kept
  in each actor's roles directory alongside a shared library. It writes, reads, removes, and
  lists them, enforcing writer authority (self, custodian, or operator), size and count
  limits, and a skill scan before any write. It binds named roles into prompts, resolving
  actor-local documents before shared ones, and raises when a required role is missing or
  still a stub. Each write and removal is recorded to the governance event log.
  - write/4 and remove/5: create, replace, or delete an actor's role document
  - resolve/3 and bind/3: look up named roles, actor-local first, then shared
  - bind!/3: like bind/3, but raises MissingRole for missing or stub roles
  - prompt_block/1: render bound roles as prompt sections
  - position_roles/4: list role names applicable to an initiative position
  """

  @identity_keys ~w(actor initiative fragment added_at source why)
  @optional_keys ~w(group_scope)
  @document_keys ~w(name purpose ends scope written_by written_at)
  @kept_identity_keys ~w(actor initiative fragment added_at why)
  @standing_name "role"
  @default_max_chars 6_000
  @default_max_files 24
  @max_purpose_chars 200

  @doors [:self, :custodian, :operator]

  @precedence_line "Where these notes conflict with your soul above, your soul holds."
  @name_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,119}\z/
  @body_key "body"

  @stub_body "Stub by design: this role carries identity only. It grows real " <>
               "scoping content when contention between this actor's simultaneous " <>
               "DAG positions is actually observed — not before."

  @spec filename(String.t(), String.t()) :: String.t()
  def filename(initiative_id, fragment) do
    "#{sanitize(initiative_id)}--#{sanitize(fragment)}.md"
  end

  @spec path(String.t(), String.t(), String.t(), String.t()) :: String.t()
  def path(base_dir, actor_id, initiative_id, fragment) do
    Path.join([base_dir, actor_id, "roles", filename(initiative_id, fragment)])
  end

  @spec stub(map()) :: {:ok, String.t()} | {:error, :missing_identity}
  def stub(attrs) when is_map(attrs) do
    fields = %{
      "actor" => fetch_attr(attrs, "actor"),
      "initiative" => fetch_attr(attrs, "initiative"),
      "fragment" => fetch_attr(attrs, "fragment") || "*",
      "added_at" => fetch_attr(attrs, "added_at") || Crane.Initiative.iso_now(),
      "source" => fetch_attr(attrs, "source") || "unknown",
      "why" => fetch_attr(attrs, "why")
    }

    if Enum.all?(["actor", "initiative", "why"], &present?(fields[&1])) do
      front = Enum.map_join(@identity_keys, "\n", fn k -> "#{k}: #{fields[k]}" end)
      front = front <> render_group_scope(fetch_attr(attrs, "group_scope"))
      {:ok, "---\n#{front}\n---\n\n#{@stub_body}\n"}
    else
      {:error, :missing_identity}
    end
  end

  defp render_group_scope(nil), do: ""

  defp render_group_scope(pairs) when is_list(pairs) do
    pairs
    |> Enum.map_join(", ", fn
      {group, role} -> "#{group}:#{role}"
      other -> to_string(other)
    end)
    |> render_group_scope()
  end

  defp render_group_scope(value) when is_binary(value) do
    case String.trim(value) do
      "" -> ""
      trimmed -> "\ngroup_scope: #{trimmed}"
    end
  end

  defp render_group_scope(_other), do: ""

  @spec parse(String.t()) :: {:ok, map()} | {:error, :no_frontmatter}
  def parse(content) when is_binary(content) do
    case Regex.run(~r/\A---\n(.*?)\n---\n?(.*)\z/ms, content, capture: :all_but_first) do
      [block, body] ->
        fields =
          for line <- String.split(block, "\n"),
              [k, v] <- [String.split(line, ":", parts: 2)],
              k = String.trim(k),
              k in @identity_keys or k in @optional_keys or k in @document_keys,
              into: %{} do
            {k, String.trim(v)}
          end

        {:ok, Map.put(fields, @body_key, String.trim(body))}

      nil ->
        {:error, :no_frontmatter}
    end
  end

  @spec content?(map()) :: boolean()
  def content?(%{@body_key => body}) when is_binary(body),
    do: body != "" and body != String.trim(@stub_body)

  def content?(_), do: false

  @min_line_chars 12
  @max_line_chars 200

  @spec line_problems(term()) :: [String.t()]
  def line_problems(role) when is_binary(role) do
    t = String.trim(role)

    cond do
      t == "" ->
        []

      String.contains?(t, ["\n", "\r"]) ->
        ["role must be ONE line (what the actor does, as a 'who does what' list reads it)"]

      String.length(t) < @min_line_chars ->
        [
          "role is too short to read (#{String.length(t)} chars, at least #{@min_line_chars}): one line, what the actor does"
        ]

      String.length(t) > @max_line_chars ->
        [
          "role is too long for one line (#{String.length(t)} chars, at most #{@max_line_chars}): one line, what the actor does"
        ]

      true ->
        []
    end
  end

  def line_problems(_), do: []

  @spec valid_name?(term()) :: boolean()
  def valid_name?(name) when is_binary(name), do: Regex.match?(@name_re, name)
  def valid_name?(_), do: false

  @spec shared_dir() :: String.t()
  def shared_dir do
    Application.get_env(:crane, :roles_path) || Application.app_dir(:crane, "priv/roles")
  end

  @spec resolve(String.t() | nil, String.t() | nil, term()) ::
          {:ok, map()} | {:error, :invalid_name | :unreadable | :not_found}
  def resolve(base_dir, actor_id, name) do
    if valid_name?(name) do
      shared_path = Path.join(shared_dir(), name <> ".md")

      candidates =
        if(is_binary(base_dir) and is_binary(actor_id) and actor_id != "",
          do: [{:actor, Path.join([base_dir, actor_id, "roles", name <> ".md"])}],
          else: []
        ) ++
          [{:shared, shared_path}]

      Enum.reduce_while(candidates, {:error, :not_found}, fn {source, path}, acc ->
        case File.read(path) do
          {:ok, content} ->
            case parse(content) do
              {:ok, fields} when source == :actor ->
                if self_written?(fields) and File.exists?(shared_path),
                  do: {:cont, acc},
                  else: {:halt, {:ok, resolved(name, source, path, fields)}}

              {:ok, fields} ->
                {:halt, {:ok, resolved(name, source, path, fields)}}

              {:error, :no_frontmatter} ->
                {:halt, {:error, :unreadable}}
            end

          {:error, _} ->
            {:cont, acc}
        end
      end)
    else
      {:error, :invalid_name}
    end
  end

  defp resolved(name, source, path, fields) do
    %{
      name: name,
      source: source,
      path: path,
      fields: Map.delete(fields, @body_key),
      body: Map.get(fields, @body_key, "")
    }
  end

  @spec self_written?(map()) :: boolean()
  def self_written?(fields) when is_map(fields) do
    case Map.get(fields, "source") do
      "self" -> true
      "custodian:" <> _ -> true
      _ -> false
    end
  end

  def self_written?(_), do: false

  defp door_written?(fields) do
    self_written?(fields) or match?("operator:" <> _, Map.get(fields, "source"))
  end

  @spec standing_name() :: String.t()
  def standing_name, do: @standing_name

  @spec max_chars() :: pos_integer()
  def max_chars, do: Application.get_env(:crane, :role_doc_max_chars, @default_max_chars)

  @spec max_files() :: pos_integer()
  def max_files, do: Application.get_env(:crane, :role_doc_max_files, @default_max_files)

  @spec shared_name?(term()) :: boolean()
  def shared_name?(name) do
    valid_name?(name) and File.exists?(Path.join(shared_dir(), name <> ".md"))
  end

  @spec shared_names() :: [String.t()]
  def shared_names do
    case File.ls(shared_dir()) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".md"))
        |> Enum.map(&Path.rootname/1)
        |> Enum.sort()

      _ ->
        []
    end
  end

  @spec standing(String.t() | nil, String.t() | nil) :: map() | nil
  def standing(base_dir, actor_id)
      when is_binary(base_dir) and is_binary(actor_id) and actor_id != "" do
    path = Path.join([base_dir, actor_id, "roles", @standing_name <> ".md"])

    with {:ok, content} <- File.read(path),
         {:ok, fields} <- parse(content),
         true <- content?(fields),
         false <- self_written?(fields) and shared_name?(@standing_name) do
      resolved(@standing_name, :actor, path, fields)
    else
      _ -> nil
    end
  rescue
    e ->
      Crane.FailSoft.record("actor_role.standing", e)
      nil
  end

  def standing(_base_dir, _actor_id), do: nil

  @spec write(String.t(), String.t(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def write(base_dir, actor_id, name, attrs) when is_map(attrs) do
    body = attrs |> get_attr(:body) |> trim_body()
    purpose = get_attr(attrs, :purpose)
    by = get_attr(attrs, :by)
    door = get_attr(attrs, :door)
    path = doc_path(base_dir, actor_id, name)

    with :ok <- check_target(base_dir, actor_id, name),
         :ok <- check_writer(by, door),
         :ok <- check_body(body),
         {:ok, purpose} <- check_purpose(purpose),
         prior <- read_prior(path),
         :ok <- check_replace(prior, name, door),
         :ok <- check_count(base_dir, actor_id, prior),
         :ok <- scan(body, purpose, actor_id, name, by, door) do
      content = render_document(name, purpose, by, door, prior)
      content = content <> body <> "\n"

      dir = Path.dirname(path)
      File.mkdir_p!(dir)
      tmp = Path.join(dir, ".#{name}.md.tmp-#{System.unique_integer([:positive])}")
      File.write!(tmp, content)
      File.rename!(tmp, path)

      sha = sha(content)
      prior_sha = prior && sha(prior.raw)

      Crane.EventLog.append("governance", "role_written", %{
        actor_id: actor_id,
        name: name,
        by: by,
        door: door,
        source: source_value(door, by),
        bytes: byte_size(content),
        chars: String.length(body),
        sha: sha,
        prior_sha: prior_sha,
        standing: name == @standing_name,
        prior_body: prior && prior.body,
        prior_fields: prior && prior.fields
      })

      {:ok,
       %{
         path: path,
         bytes: byte_size(content),
         chars: String.length(body),
         sha: sha,
         replaced?: prior != nil,
         prior_sha: prior_sha
       }}
    end
  end

  def write(_base_dir, _actor_id, _name, _attrs), do: {:error, :invalid_attrs}

  @spec remove(String.t(), String.t(), String.t(), String.t(), atom()) ::
          {:ok, map()} | {:error, term()}
  def remove(base_dir, actor_id, name, by, door \\ :self) do
    path = doc_path(base_dir, actor_id, name)

    with :ok <- check_name(actor_id, name),
         :ok <- check_writer(by, door) do
      case read_prior(path) do
        nil ->
          {:error, :not_found}

        prior ->
          if door != :operator and not door_written?(prior.fields) do
            {:error, {:upstream_document, name}}
          else
            File.rm!(path)
            prior_sha = sha(prior.raw)

            Crane.EventLog.append("governance", "role_removed", %{
              actor_id: actor_id,
              name: name,
              by: by,
              door: door,
              prior_sha: prior_sha,
              standing: name == @standing_name,
              prior_body: prior.body,
              prior_fields: prior.fields
            })

            {:ok, %{path: path, prior_sha: prior_sha}}
          end
      end
    end
  end

  defp doc_path(base_dir, actor_id, name)
       when is_binary(base_dir) and is_binary(actor_id) and is_binary(name),
       do: Path.join([base_dir, actor_id, "roles", name <> ".md"])

  defp doc_path(_, _, _), do: nil

  defp check_name(actor_id, name) do
    cond do
      not valid_name?(actor_id) -> {:error, :invalid_actor}
      not valid_name?(name) -> {:error, :invalid_name}
      true -> :ok
    end
  end

  defp check_target(base_dir, actor_id, name) do
    cond do
      not is_binary(base_dir) ->
        {:error, :invalid_base_dir}

      true ->
        with :ok <- check_name(actor_id, name) do
          if shared_name?(name), do: {:error, {:shared_name, name}}, else: :ok
        end
    end
  end

  defp check_writer(by, door) do
    cond do
      door not in @doors -> {:error, :invalid_door}
      not valid_name?(by) -> {:error, :invalid_by}
      true -> :ok
    end
  end

  defp check_body(body) do
    max = max_chars()

    cond do
      not is_binary(body) or body == "" -> {:error, :empty_body}
      String.starts_with?(body, "---") -> {:error, :body_has_frontmatter}
      (n = String.length(body)) > max -> {:error, {:too_long, n, max}}
      true -> :ok
    end
  end

  defp check_purpose(nil), do: {:ok, nil}

  defp check_purpose(p) when is_binary(p) do
    t = String.trim(p)

    cond do
      t == "" ->
        {:ok, nil}

      String.contains?(t, ["\n", "\r"]) ->
        {:error, {:bad_purpose, :not_one_line}}

      (n = String.length(t)) > @max_purpose_chars ->
        {:error, {:bad_purpose, {:too_long, n, @max_purpose_chars}}}

      true ->
        {:ok, t}
    end
  end

  defp check_purpose(_), do: {:error, {:bad_purpose, :not_text}}

  defp read_prior(nil), do: nil

  defp read_prior(path) do
    case File.read(path) do
      {:ok, raw} ->
        case parse(raw) do
          {:ok, fields} ->
            %{
              raw: raw,
              body: Map.get(fields, @body_key, ""),
              fields: Map.delete(fields, @body_key),
              stub?: not content?(fields)
            }

          {:error, :no_frontmatter} ->
            %{raw: raw, body: raw, fields: %{}, stub?: false}
        end

      {:error, _} ->
        nil
    end
  end

  defp check_replace(nil, _name, _door), do: :ok

  defp check_replace(prior, name, door) do
    cond do
      Map.has_key?(prior.fields, "group_scope") -> {:error, {:declares_group_scope, name}}
      door == :operator -> :ok
      prior.stub? -> :ok
      door_written?(prior.fields) -> :ok
      true -> {:error, {:upstream_document, name}}
    end
  end

  defp check_count(_base_dir, _actor_id, prior) when prior != nil, do: :ok

  defp check_count(base_dir, actor_id, nil) do
    max = max_files()

    n =
      case File.ls(Path.join([base_dir, actor_id, "roles"])) do
        {:ok, files} ->
          Enum.count(files, &(String.ends_with?(&1, ".md") and not String.starts_with?(&1, ".")))

        _ ->
          0
      end

    if n + 1 > max, do: {:error, {:too_many, n + 1, max}}, else: :ok
  end

  defp scan(body, purpose, actor_id, name, by, door) do
    case Crane.SkillGuard.scan(body <> "\n" <> (purpose || "")) do
      :ok ->
        :ok

      {:error, {:flagged, findings}} = err ->
        Crane.EventLog.append("governance", "role_write_blocked", %{
          actor_id: actor_id,
          name: name,
          by: by,
          door: door,
          reason: "skill_guard",
          findings:
            Enum.map(findings, &%{category: &1.category, label: &1.label, match: &1.match})
        })

        err
    end
  end

  defp render_document(name, purpose, by, door, prior) do
    kept =
      for k <- @kept_identity_keys,
          prior != nil,
          v = Map.get(prior.fields, k),
          is_binary(v) and v != "",
          do: {k, v}

    keys =
      kept ++
        [{"name", name}] ++
        if(purpose, do: [{"purpose", purpose}], else: []) ++
        [
          {"source", source_value(door, by)},
          {"written_by", by},
          {"written_at", Crane.Initiative.iso_now()}
        ]

    "---\n" <> Enum.map_join(keys, "\n", fn {k, v} -> "#{k}: #{v}" end) <> "\n---\n\n"
  end

  defp source_value(:self, _by), do: "self"
  defp source_value(:custodian, by), do: "custodian:#{by}"
  defp source_value(:operator, by), do: "operator:#{by}"

  defp sha(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

  defp trim_body(b) when is_binary(b), do: String.trim(b)
  defp trim_body(_), do: nil

  defp get_attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  @spec bind(String.t() | nil, String.t() | nil, term()) ::
          %{bound: [map()], stubs: [String.t()], missing: [String.t()]}
  def bind(base_dir, actor_id, names) when is_list(names) do
    names
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.reduce(%{bound: [], stubs: [], missing: []}, fn name, acc ->
      case resolve(base_dir, actor_id, name) do
        {:ok, %{body: body} = role} ->
          if content?(%{@body_key => body}),
            do: %{acc | bound: [role | acc.bound]},
            else: %{acc | stubs: [name | acc.stubs]}

        {:error, _} ->
          %{acc | missing: [name | acc.missing]}
      end
    end)
    |> then(fn acc ->
      %{
        bound: Enum.reverse(acc.bound),
        stubs: Enum.reverse(acc.stubs),
        missing: Enum.reverse(acc.missing)
      }
    end)
  rescue
    e ->
      Crane.FailSoft.record("actor_role.bind", e)
      %{bound: [], stubs: [], missing: Enum.filter(List.wrap(names), &is_binary/1)}
  end

  def bind(_base_dir, _actor_id, _names), do: %{bound: [], stubs: [], missing: []}

  defmodule MissingRole do
    @moduledoc false
    defexception [:kind, :names, :actor_id, :message]

    @impl true
    def exception(opts) do
      kind = Keyword.fetch!(opts, :kind)
      names = Keyword.get(opts, :names, [])
      actor = Keyword.get(opts, :actor_id)

      message =
        case kind do
          :document ->
            "role document#{if length(names) == 1, do: "", else: "s"} #{inspect(names)} not found" <>
              if(is_binary(actor), do: " for actor '#{actor}'", else: " (shared library only)") <>
              " — a job that requires a role must not run without it"

          :line ->
            "actor '#{actor}' has no `role:` line in its soul — every acting actor needs one"
        end

      %__MODULE__{kind: kind, names: names, actor_id: actor, message: message}
    end
  end

  @spec bind!(String.t() | nil, String.t() | nil, [String.t()]) :: %{
          bound: [map()],
          stubs: [],
          missing: []
        }
  def bind!(base_dir, actor_id, names) when is_list(names) do
    case bind(base_dir, actor_id, names) do
      %{stubs: [], missing: []} = ok ->
        requested = names |> Enum.filter(&is_binary/1) |> Enum.uniq()
        bound = Enum.map(ok.bound, & &1.name)

        case requested -- bound do
          [] -> ok
          lost -> raise MissingRole, kind: :document, names: lost, actor_id: actor_id
        end

      %{stubs: stubs, missing: missing} ->
        raise MissingRole, kind: :document, names: missing ++ stubs, actor_id: actor_id
    end
  end

  @spec position_roles(String.t(), String.t(), String.t(), String.t()) :: [String.t()]
  def position_roles(base_dir, actor_id, initiative_id, fragment)
      when is_binary(base_dir) and is_binary(actor_id) and is_binary(initiative_id) and
             is_binary(fragment) do
    [filename(initiative_id, "*"), filename(initiative_id, fragment)]
    |> Enum.uniq()
    |> Enum.map(&Path.rootname/1)
    |> Enum.filter(fn name ->
      case resolve(base_dir, actor_id, name) do
        {:ok, %{source: :actor, body: body}} -> content?(%{@body_key => body})
        _ -> false
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("actor_role.position_roles", e)
      []
  end

  def position_roles(_base_dir, _actor_id, _initiative_id, _fragment), do: []

  @spec prompt_block([map()]) :: String.t()
  def prompt_block(roles) when is_list(roles) do
    roles
    |> Enum.filter(fn r -> is_map(r) and content?(%{@body_key => Map.get(r, :body)}) end)
    |> Enum.map(fn %{name: name, body: body} = r ->
      fields = Map.get(r, :fields, %{})
      ends = Map.get(fields, "ends")
      purpose = Map.get(fields, "purpose")

      purpose_line =
        if is_binary(purpose) and purpose != "", do: "Purpose: #{purpose}\n", else: ""

      case notes_header(name, fields) do
        nil ->
          header =
            "## ROLE: #{name}" <>
              if(is_binary(ends) and ends != "", do: " (ends: #{ends})", else: "")

          header <> "\n" <> purpose_line <> body

        notes ->
          notes <> "\n" <> @precedence_line <> "\n" <> purpose_line <> body
      end
    end)
    |> Enum.join("\n\n")
  rescue
    e ->
      Crane.FailSoft.record("actor_role.prompt_block", e)
      ""
  end

  def prompt_block(_), do: ""

  defp notes_header(name, fields) do
    date = written_date(Map.get(fields, "written_at"))

    case Map.get(fields, "source") do
      "self" ->
        "## ROLE NOTES: #{name} — written by you (#{date}), not reviewed"

      "custodian:" <> who ->
        "## ROLE NOTES: #{name} — written for you by #{who} (#{date}), not reviewed"

      _ ->
        nil
    end
  end

  defp written_date(at) when is_binary(at) and byte_size(at) >= 10, do: binary_part(at, 0, 10)
  defp written_date(_), do: "undated"

  @spec group_scope(map()) :: [{String.t(), String.t() | nil}]
  def group_scope(fields) when is_map(fields) do
    case Map.get(fields, "group_scope") do
      value when is_binary(value) ->
        value
        |> String.split(",")
        |> Enum.flat_map(fn entry ->
          case entry |> String.trim() |> String.split(":", parts: 2) do
            [""] -> []
            [group] -> [{String.trim(group), nil}]
            [group, role] -> [{String.trim(group), blank_to_nil(String.trim(role))}]
          end
        end)
        |> Enum.reject(fn {group, _role} -> group == "" end)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  def group_scope(_other), do: []

  @spec leads_group?(String.t(), String.t(), String.t()) :: boolean()
  def leads_group?(base_dir, actor_id, group_id)
      when is_binary(base_dir) and is_binary(actor_id) and is_binary(group_id) do
    base_dir
    |> list_roles(actor_id)
    |> Enum.any?(fn fields ->
      Enum.any?(group_scope(fields), fn {group, _role} -> group == group_id end)
    end)
  rescue
    _ -> false
  end

  def leads_group?(_base_dir, _actor_id, _group_id), do: false

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(role), do: role

  @spec list_roles(String.t(), String.t()) :: [map()]
  def list_roles(base_dir, actor_id) do
    dir = Path.join([base_dir, actor_id, "roles"])

    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            String.ends_with?(name, ".md"),
            {:ok, content} <- [File.read(Path.join(dir, name))],
            {:ok, fields} <- [parse(content)] do
          fields
        end

      {:error, _} ->
        []
    end
  end

  @spec documents(String.t(), String.t()) :: [map()]
  def documents(base_dir, actor_id) when is_binary(base_dir) and is_binary(actor_id) do
    dir = Path.join([base_dir, actor_id, "roles"])

    case File.ls(dir) do
      {:ok, names} ->
        for file <- Enum.sort(names),
            String.ends_with?(file, ".md"),
            {:ok, content} <- [File.read(Path.join(dir, file))],
            {:ok, fields} <- [parse(content)] do
          body = Map.get(fields, @body_key, "")

          %{
            name: Path.rootname(file),
            fields: Map.delete(fields, @body_key),
            chars: String.length(body),
            content?: content?(fields)
          }
        end

      {:error, _} ->
        []
    end
  end

  def documents(_base_dir, _actor_id), do: []

  defp sanitize("*"), do: "any"
  defp sanitize(part), do: String.replace(part, ~r/[^A-Za-z0-9._-]/, "-")

  defp present?(v), do: is_binary(v) and v != ""
  defp fetch_attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, atom_key(key))

  defp atom_key("actor"), do: :actor
  defp atom_key("initiative"), do: :initiative
  defp atom_key("fragment"), do: :fragment
  defp atom_key("added_at"), do: :added_at
  defp atom_key("source"), do: :source
  defp atom_key("why"), do: :why
  defp atom_key("group_scope"), do: :group_scope
end
