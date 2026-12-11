# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.StructuredOutput do
  @moduledoc """
  Negotiates structured-output response formats for vendor models. It maps a requested
  response format to one of the modes json_schema, json_object, or none, and checks which
  modes a given vendor and model support. Modes that have been withdrawn for a vendor and
  model at runtime are subtracted from the registry's list, and each withdrawal is recorded
  and logged to the vendor:capability event stream.
  - fit/3 returns the response format to send, downgrading json_schema to json_object when
    only that mode is supported.
  - modes/2 returns the registry's supported modes minus any withdrawn ones.
  - withdraw/4 marks a mode as unusable for a vendor and model and appends a
    structured_output_withdrawn event.
  - withdrawals/0 lists recorded withdrawals, and reset/0 clears them.
  - for_escalation/3 returns the response format only when the model is an escalation entry
    for the vendor and supports that mode.
  """

  alias Crane.Vendor.ModelRegistry
  alias Crane.EventLog

  @stream "vendor:capability"

  @type mode :: :json_schema | :json_object | :none

  @spec requested_mode(map() | nil) :: mode()
  def requested_mode(%{"type" => "json_schema"}), do: :json_schema
  def requested_mode(%{"type" => "json_object"}), do: :json_object
  def requested_mode(_), do: :none

  @spec fit(atom(), String.t() | nil, map() | nil) :: {map() | nil, mode()}
  def fit(vendor, model, response_format) do
    case requested_mode(response_format) do
      :none ->
        {nil, :none}

      wanted ->
        modes = modes(vendor, model)

        cond do
          wanted in modes ->
            {response_format, wanted}

          wanted == :json_schema and :json_object in modes ->
            {%{"type" => "json_object"}, :json_object}

          true ->
            {nil, :none}
        end
    end
  end

  @spec capable_of(atom(), String.t(), mode()) :: boolean()
  def capable_of(_vendor, _model, :none), do: true
  def capable_of(vendor, model, mode), do: mode in modes(vendor, model)

  @spec modes(atom(), String.t() | nil) :: [mode()]
  def modes(vendor, model) when is_binary(model) do
    ModelRegistry.structured_output_modes(vendor, model) -- withdrawn(vendor, model)
  end

  def modes(_vendor, _model), do: []

  @spec withdrawn(atom(), String.t() | nil) :: [mode()]
  def withdrawn(vendor, model) when is_binary(model) do
    case :persistent_term.get({__MODULE__, vendor, model}, nil) do
      %{withdrawn: ws} -> ws
      _ -> []
    end
  end

  def withdrawn(_vendor, _model), do: []

  @spec withdraw(atom(), String.t(), mode(), map()) :: {:ok, [mode()]}
  def withdraw(vendor, model, mode, meta \\ %{})
      when is_atom(vendor) and is_binary(model) and mode in [:json_schema, :json_object] do
    key = {__MODULE__, vendor, model}
    prior = withdrawn(vendor, model)

    if mode in prior do
      {:ok, modes(vendor, model)}
    else
      now = DateTime.utc_now()
      :persistent_term.put(key, %{withdrawn: [mode | prior], at: now})
      remaining = modes(vendor, model)

      EventLog.append(@stream, "structured_output_withdrawn", %{
        vendor: to_string(vendor),
        model: model,
        mode: to_string(mode),
        remaining: Enum.map(remaining, &to_string/1),
        registry: Enum.map(ModelRegistry.structured_output_modes(vendor, model), &to_string/1),
        job_id: Map.get(meta, :job_id),
        status: Map.get(meta, :status),
        code: Map.get(meta, :code),
        message:
          Map.get(meta, :message) && String.slice(to_string(Map.get(meta, :message)), 0, 300),
        at: DateTime.to_iso8601(now)
      })

      {:ok, remaining}
    end
  end

  def withdraw(_vendor, _model, _mode, _meta), do: {:ok, []}

  @spec withdrawals() :: [map()]
  def withdrawals do
    for {{__MODULE__, vendor, model}, %{withdrawn: ws, at: at}} <- :persistent_term.get(),
        do: %{vendor: vendor, model: model, withdrawn: ws, at: at}
  end

  @doc false
  def reset do
    for {{__MODULE__, _, _} = key, _} <- :persistent_term.get(), do: :persistent_term.erase(key)
    :ok
  end

  @spec for_escalation(atom(), String.t() | nil, map() | nil) :: map() | nil
  def for_escalation(vendor, model, response_format) when is_binary(model) do
    mode = requested_mode(response_format)

    if mode != :none and capable_of(vendor, model, mode) and
         Enum.any?(ModelRegistry.escalation_entries(vendor), &(&1.model == model)),
       do: response_format
  end

  def for_escalation(_vendor, _model, _response_format), do: nil
end
