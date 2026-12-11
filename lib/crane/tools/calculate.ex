# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Calculate do
  @moduledoc """
  Evaluates arithmetic and scientific expressions for the calculate tool. The expression
  string is parsed with Code.string_to_quoted/2 without being evaluated, the resulting syntax
  tree is checked against an allowlist of operators, functions, and the constants pi and e,
  and then folded by a local interpreter. Input is capped at 500 bytes, and powers are
  rejected when their result would exceed 4096 bits. Failures are returned as schema or
  execution errors.
  - manifest/0 declares the tool's reach as pure.
  - describe/0 gives the tool name, its capabilities, and its single required expression
    parameter.
  - execute/1 trims the input, rejects empty strings, and returns the trimmed expression with
    its numeric result.
  """
  @behaviour Crane.Tool

  @max_length 500
  @max_result_bits 4096

  @binary_ops [:+, :-, :*, :/, :**]
  @unary_ops [:+, :-]
  @functions %{
    sqrt: 1,
    abs: 1,
    round: 1,
    ceil: 1,
    floor: 1,
    log: 1,
    log2: 1,
    log10: 1,
    sin: 1,
    cos: 1,
    tan: 1
  }
  @constants [:pi, :e]

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:pure],
      note:
        "Arithmetic only, enforced structurally: parse with " <>
          "Code.string_to_quoted/2 (which does not evaluate), walk the tree " <>
          "against an explicit operator/function allowlist, then fold it with a " <>
          "local interpreter. Nothing is evaluated, so the reach audit observes " <>
          "no code-execution primitive and none needs to be suppressed."
    )
  end

  @impl true
  def describe do
    %{
      name: "calculate",
      capabilities: ["arithmetic", "scientific-calculation", "expression-evaluation"],
      description:
        "Evaluate an arithmetic or scientific expression. " <>
          "Supports: +, -, *, /, ** (power, also written ^), parentheses, " <>
          "sqrt(), abs(), round(), ceil(), floor(), log(), log2(), log10(), " <>
          "sin(), cos(), tan(), and the constants pi and e. " <>
          "Example: \"(150 * 10) + (230 * 25) + (80 * 50)\"",
      params: [
        %{
          name: "expression",
          type: "string",
          required: true,
          description: "the arithmetic expression to evaluate",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"expression" => expr}) when is_binary(expr) do
    sanitized = String.trim(expr)

    if sanitized == "" do
      {:error, :schema, "expression cannot be empty"}
    else
      case safe_eval(sanitized) do
        {:ok, result} -> {:ok, %{expression: sanitized, result: result}}
        {:error, reason} -> {:error, :execution, reason}
      end
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'expression' (string)"}

  defp safe_eval(expr) when byte_size(expr) > @max_length do
    {:error, "expression is too long (#{byte_size(expr)} bytes, limit #{@max_length})"}
  end

  defp safe_eval(expr) do
    with {:ok, ast} <- parse(expr),
         :ok <- validate(ast),
         {:ok, result} <- reduce(ast) do
      if is_number(result) do
        {:ok, result}
      else
        {:error, "expression did not produce a number: #{inspect(result)}"}
      end
    end
  end

  defp parse(expr) do
    case Code.string_to_quoted(String.replace(expr, "^", "**"), existing_atoms_only: true) do
      {:ok, ast} -> {:ok, ast}
      {:error, _} -> {:error, "could not parse expression: #{expr}"}
    end
  rescue
    e -> {:error, "could not parse expression: #{Exception.message(e)}"}
  end

  defp validate(n) when is_integer(n) or is_float(n), do: :ok

  defp validate({op, _meta, [a, b]}) when op in @binary_ops do
    with :ok <- validate(a), do: validate(b)
  end

  defp validate({op, _meta, [a]}) when op in @unary_ops, do: validate(a)

  defp validate({:__block__, _meta, _args}) do
    {:error, "only a single expression is allowed"}
  end

  defp validate({name, _meta, ctx}) when is_atom(name) and is_atom(ctx) do
    if name in @constants do
      :ok
    else
      {:error, "unknown name: #{name}"}
    end
  end

  defp validate({name, _meta, args} = node) when is_list(args) do
    arity = length(args)

    cond do
      name in @constants and arity == 0 ->
        :ok

      Map.get(@functions, name) == arity ->
        validate_all(args)

      is_atom(name) and Map.has_key?(@functions, name) ->
        {:error, "#{name} takes #{@functions[name]} argument(s), got #{arity}"}

      true ->
        {:error, "not allowed in an arithmetic expression: #{snippet(node)}"}
    end
  end

  defp validate(other) do
    {:error, "not allowed in an arithmetic expression: #{snippet(other)}"}
  end

  defp validate_all(nodes) do
    Enum.reduce_while(nodes, :ok, fn node, :ok ->
      case validate(node) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp snippet(node) do
    node |> Macro.to_string() |> String.slice(0, 80)
  rescue
    _ -> inspect(node) |> String.slice(0, 80)
  end

  defp reduce(ast) do
    {:ok, eval(ast)}
  rescue
    e in RuntimeError -> {:error, Exception.message(e)}
    e -> {:error, "evaluation error: #{Exception.message(e)}"}
  end

  defp eval(n) when is_integer(n) or is_float(n), do: n

  defp eval({:+, _, [a, b]}), do: eval(a) + eval(b)
  defp eval({:-, _, [a, b]}), do: eval(a) - eval(b)
  defp eval({:*, _, [a, b]}), do: eval(a) * eval(b)
  defp eval({:/, _, [a, b]}), do: divide(eval(a), eval(b))
  defp eval({:**, _, [a, b]}), do: power(eval(a), eval(b))

  defp eval({:+, _, [a]}), do: +eval(a)
  defp eval({:-, _, [a]}), do: -eval(a)

  defp eval({:pi, _, _}), do: :math.pi()
  defp eval({:e, _, _}), do: :math.exp(1)

  defp eval({:sqrt, _, [a]}), do: :math.sqrt(nonneg!(:sqrt, eval(a)))
  defp eval({:log, _, [a]}), do: :math.log(positive!(:log, eval(a)))
  defp eval({:log2, _, [a]}), do: :math.log2(positive!(:log2, eval(a)))
  defp eval({:log10, _, [a]}), do: :math.log10(positive!(:log10, eval(a)))
  defp eval({:sin, _, [a]}), do: :math.sin(eval(a))
  defp eval({:cos, _, [a]}), do: :math.cos(eval(a))
  defp eval({:tan, _, [a]}), do: :math.tan(eval(a))
  defp eval({:abs, _, [a]}), do: abs(eval(a))
  defp eval({:round, _, [a]}), do: round(eval(a))
  defp eval({:ceil, _, [a]}), do: ceil(eval(a))
  defp eval({:floor, _, [a]}), do: floor(eval(a))

  defp divide(_a, b) when b == 0, do: raise(RuntimeError, "division by zero")
  defp divide(a, b), do: a / b

  defp power(base, exp) when is_integer(base) and is_integer(exp) and exp >= 0 do
    check_size!(base, exp)
    Integer.pow(base, exp)
  end

  defp power(base, exp) do
    if base == 0 and exp < 0 do
      raise RuntimeError, "division by zero"
    end

    check_size!(base, exp)

    try do
      :math.pow(base, exp)
    rescue
      ArithmeticError -> reraise RuntimeError, "result is out of range", __STACKTRACE__
    end
  end

  defp check_size!(base, exp) do
    bits = magnitude_bits(base)

    if bits > 0 and abs(exp) * bits > @max_result_bits do
      raise RuntimeError, "result would exceed the #{@max_result_bits}-bit size limit"
    end

    :ok
  end

  defp magnitude_bits(base) when is_integer(base) do
    a = abs(base)
    if a <= 1, do: 0, else: byte_size(Integer.to_string(a, 2))
  end

  defp magnitude_bits(base) when is_float(base) do
    a = abs(base)
    if a <= 1.0, do: 0, else: :math.log2(a)
  end

  defp nonneg!(_fun, n) when n >= 0, do: n
  defp nonneg!(fun, n), do: raise(RuntimeError, "#{fun} is undefined for #{n}")

  defp positive!(_fun, n) when n > 0, do: n
  defp positive!(fun, n), do: raise(RuntimeError, "#{fun} is undefined for #{n}")
end
