defmodule Hearth.Diff.Messages do
  @moduledoc false

  # Every user-facing text `mix hearth.diff` prints: the drift report
  # for one integration, and the task's own halts. Pure: strings in,
  # strings out.

  alias Hearth.Integration.Messages, as: IntegrationMessages
  alias Hearth.Spec.Drift
  alias Hearth.Spec.Drift.Docs
  alias Hearth.Spec.Operation

  @type report :: %{
          key: atom(),
          source: String.t(),
          changes: [Drift.change()],
          unlisted: [Operation.t()],
          source_state: :unchanged | :changed | {:changed, [atom()]} | nil,
          entry_source?: boolean(),
          stale: [Hearth.Spec.Overrides.stale()],
          strict: %{docs: [Docs.change()], unlisted?: boolean()} | nil
        }

  # `source_state` — how the compared source relates to the entry's
  # `source_sha256`: `:unchanged`, `:changed` (`{:changed, keys}` for
  # `sources:`), or `nil` when there's nothing recorded. `entry_source?`
  # — whether `source` is the entry's own `source:` (or a `--source`
  # candidate). `stale` — the entry's overrides that match nothing in the
  # source. They ride in the report because Igniter prints only the
  # issues when there are any. `strict` — under `--fail-on source`, the
  # documentation changes and whether the pruned spec changed in a part
  # they don't cover; a source that isn't the recorded one is then a
  # failure to explain.
  @spec report(report()) :: String.t()
  def report(%{key: key, source: source, changes: changes} = report) do
    [
      header(report),
      source_line(report.source_state, changes, report.entry_source?),
      section("Auth", Enum.filter(changes, &(&1.area == :auth))),
      section("Operations", Enum.filter(changes, &(&1.area == :operation))),
      section("Schemas", Enum.filter(changes, &(&1.area == :schema))),
      docs_section(report.strict),
      unlisted_change(report),
      unlisted_section(report.unlisted),
      footer(key, source, changes, report.entry_source?),
      accept(report),
      stale_section(key, source, report.stale)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  defp header(%{key: key, source: source, changes: [_ | _]}),
    do: "hearth.diff: #{key} has drifted from #{source}."

  defp header(%{key: key, source: source} = report) do
    buts =
      Enum.reject([source_but(report), report.stale != [] && stale_count(report.stale)], &(!&1))

    but = if buts == [], do: "", else: ", but #{Enum.join(buts, ", and ")}"
    "hearth.diff: #{key}: no drift against #{source}#{but}."
  end

  defp source_but(%{strict: nil}), do: nil
  defp source_but(%{source_state: :unchanged}), do: nil
  defp source_but(%{source_state: nil}), do: "there is no `source_sha256` to check it against"
  defp source_but(%{entry_source?: false}), do: "it isn't the recorded source"
  defp source_but(_changed), do: "the source changed"

  defp stale_count([_one]), do: "1 override matches nothing"
  defp stale_count(stale), do: "#{length(stale)} overrides match nothing"

  defp stale_section(_key, _source, []), do: nil

  defp stale_section(key, source, stale) do
    IntegrationMessages.stale_overrides_notice(key, source, stale) <>
      "Remove them from `overrides:` in .hearth.exs — no regen needed."
  end

  defp source_line(nil, _changes, _entry_source?), do: nil

  defp source_line(:changed, _changes, false),
    do: "It differs from the source recorded at the last gen or sync."

  defp source_line(:unchanged, _changes, false),
    do: "It is identical to the source recorded at the last gen or sync."

  defp source_line(:changed, _changes, true), do: "The source changed since the last gen or sync."

  defp source_line({:changed, keys}, _changes, _entry_source?),
    do: "#{Enum.join(keys, ", ")} changed since the last gen or sync."

  defp source_line(:unchanged, [], true),
    do: "The source is unchanged since the last gen or sync."

  defp source_line(:unchanged, _changes, true) do
    "The source is unchanged since the last gen or sync, so the drift comes " <>
      "from local edits — to `tags:`, `overrides:` or the pruned spec — or from " <>
      "a Hearth upgrade that prunes or merges differently."
  end

  defp section(_title, []), do: nil

  defp section(title, changes) do
    "#{title}:\n" <> Enum.map_join(changes, "\n", &"  #{Drift.format(&1)}")
  end

  defp docs_section(%{docs: [_ | _] = docs}) do
    "Documentation:\n" <>
      Enum.map_join(docs, "\n", &("  " <> String.replace(Docs.format(&1), "\n", "\n  ")))
  end

  defp docs_section(_strict), do: nil

  # Beside drift, the pruned spec is expected to differ.
  defp unlisted_change(%{changes: [], strict: %{unlisted?: true}}) do
    "The pruned spec also changes in a part this report doesn't list, such as\n" <>
      "servers or extensions. After `--sync`, version control shows it."
  end

  defp unlisted_change(%{changes: [], strict: %{docs: []}, source_state: state})
       when state not in [nil, :unchanged] do
    "Nothing in the pruned spec changed with it: the change is in operations\n" <>
      "`tags:` doesn't select, in formatting, or in something Hearth leaves out."
  end

  defp unlisted_change(_report), do: nil

  defp unlisted_section([]), do: nil

  defp unlisted_section(operations) do
    lines = Enum.map_join(operations, "\n", &"  · #{operation_label(&1)}")

    """
    New upstream operations not selected by `tags:` — list them under
    `include:` or `exclude:` to decide:

    #{lines}\
    """
  end

  defp operation_label(%Operation{method: method, path: path} = op) do
    case op.operation_id do
      nil -> "#{method} #{path}"
      id -> "#{method} #{path} (#{id})"
    end
  end

  defp footer(_key, _source, [], _entry_source?), do: nil

  defp footer(key, source, changes, entry_source?) do
    breaking = Enum.count(changes, & &1.breaking?)
    count = "#{length(changes)} #{if length(changes) == 1, do: "change", else: "changes"}"

    tally =
      if breaking == 0, do: "#{count}, none breaking.", else: "#{count} (#{breaking} breaking)."

    apply =
      if entry_source?,
        do: "Apply them with:",
        else: "To apply them, point `source:` at #{source} in .hearth.exs and run:"

    "#{tally} #{apply}\n\n  mix hearth.regen #{key} --sync"
  end

  # With drift, `footer/4` already says what to run.
  defp accept(%{changes: [], strict: %{}, source_state: state} = report)
       when state != :unchanged do
    lead =
      cond do
        not report.entry_source? ->
          "To accept it, point `source:` at #{report.source} in .hearth.exs and run:"

        is_nil(state) ->
          "Record it with:"

        true ->
          "Accept it with:"
      end

    "#{lead}\n\n  mix hearth.regen #{report.key} --sync"
  end

  defp accept(_report), do: nil

  def missing_spec_message(key, spec_path) do
    """
    hearth.diff: no pruned spec for #{key} at #{spec_path}. Re-create it
    from the source:

      mix hearth.regen #{key} --sync
    """
  end

  def bad_fail_on_message(value) do
    """
    hearth.diff: --fail-on must be `any`, `drift`, `breaking` or `source`, got #{inspect(value)}.
    """
  end

  def source_needs_one_message do
    """
    hearth.diff: --source compares exactly one integration against another spec.

      mix hearth.diff stripe --source priv/specs/stripe-2026-10.yaml
    """
  end

  def failed_to_parse_message(spec_path, reason) do
    "hearth.diff: failed to parse #{spec_path}: #{format_reason(reason)}"
  end

  defp format_reason(%{__exception__: true} = ex), do: Exception.message(ex)
  defp format_reason(reason), do: inspect(reason)
end
