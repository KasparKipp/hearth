defmodule Mix.Tasks.Hearth.Diff.Docs do
  @moduledoc false

  def short_doc do
    "Reports drift between Hearth integrations and their source specs. Requires igniter to run."
  end

  def example do
    "mix hearth.diff stripe"
  end

  def long_doc do
    """
    #{short_doc()}

    ## Usage

        mix hearth.diff <integration>[,<integration>...] [--fail-on any|drift|breaking|source]
        mix hearth.diff --all [--fail-on any|drift|breaking|source]
        mix hearth.diff <integration> --source <spec> [--fail-on any|drift|breaking|source]

    Re-prunes each integration's source spec (its `.hearth.exs`
    `source:`) with the entry's `tags:`, and compares the result with
    the pruned spec in `priv/hearth/`. It lists every change:
    operations added, removed, moved or renamed; parameters, request
    bodies and responses; and component schemas — properties, required
    fields, enum values, types, nullability, and constraints such as
    `maxLength`, `pattern`, `format` or `additionalProperties`. Each
    change is marked breaking or not: breaking when a request schema
    accepts less (a new required field, a lower `maxLength`) or a
    response schema may return more (a gained enum value, a field no
    longer required). A `readOnly` property never breaks requests, a
    `writeOnly` one never breaks responses.
    Documentation-only changes are ignored, except under
    `--fail-on source`. An operationId rename at
    the same method and path is drift, not breaking: the report names
    the call sites to rename, and `--sync` keeps the operation selected.

    It also lists new upstream operations that `tags:` doesn't select,
    so you can decide on them. Those don't fail the run by themselves.

    And it lists the entry's overrides that match nothing in the
    source — a typo, a path or operationId renamed upstream, or a patch
    the source now has itself. Remove them from `overrides:`; no regen
    is needed.

    An entry's `build:` (a Mix task that writes the source) runs first;
    when it fails, diff halts without reading the source. `--source`
    skips it.

    `hearth.diff` writes nothing itself. It exits non-zero when it finds
    drift or overrides that match nothing, so it can run in CI. Apply
    the drift with `mix hearth.regen <integration> --sync`.

    The entry's `source_sha256`, recorded by `gen` and `--sync`, tells
    whether the source changed since then, or the drift comes from a
    local edit.

    ## Options

      * `--all` — check every integration in `.hearth.exs`.
      * `--source <spec>` — compare one integration against another
        local spec file, e.g. a newer version, without editing
        `.hearth.exs`.
      * `--fail-on any|drift|breaking|source` — `any` (the default)
        fails on any drift or on overrides that match nothing;
        `drift` fails on any drift, reporting the overrides;
        `breaking` only on breaking changes, reporting the rest;
        `source` fails on everything `any` does, and whenever the
        source's checksum isn't the recorded `source_sha256`: a changed
        description, an operation `tags:` doesn't select, even
        formatting. It also prints the old and new text of changed
        documentation: that of the pruned spec's operations, schemas
        and tags, and its `info`. Accept a change with
        `mix hearth.regen <integration> --sync`, which records the new
        checksum.
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Hearth.Diff do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"

    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    alias Hearth.Config
    alias Hearth.Config.Project
    alias Hearth.Diff.Messages
    alias Hearth.Fs.Content
    alias Hearth.Integration.Messages, as: IntegrationMessages
    alias Hearth.Integration.Names
    alias Hearth.Integration.Reprune
    alias Hearth.Spec.Drift
    alias Hearth.Spec.Drift.Docs, as: DriftDocs
    alias Hearth.Spec.Loader
    alias Hearth.Spec.Selection

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :hearth,
        schema: [all: :boolean, source: :string, fail_on: :string],
        positional: [{:integrations, optional: true}],
        installs: [],
        example: __MODULE__.Docs.example()
      }
    end

    # What `--fail-on` fails on is reported as an Igniter issue; exit
    # non-zero then, so CI fails. Igniter itself only prints issues.
    @impl Mix.Task
    def run(argv) do
      case super(argv) do
        :issues -> exit({:shutdown, 1})
        result -> result
      end
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      with {:ok, fail_on} <- fail_on(igniter),
           {:ok, igniter, %{integrations: integrations, registry: registry}} <-
             Project.load(igniter),
           igniter = Igniter.assign(igniter, :hearth_registry, registry),
           {:ok, selected} <- select(igniter, integrations),
           :ok <- check_source(igniter, selected) do
        Enum.reduce(selected, igniter, &diff(&2, &1, fail_on))
      else
        {:error, message} -> Igniter.add_issue(igniter, message)
      end
    end

    defp fail_on(igniter) do
      case igniter.args.options[:fail_on] do
        nil -> {:ok, :any}
        "any" -> {:ok, :any}
        "drift" -> {:ok, :drift}
        "breaking" -> {:ok, :breaking}
        "source" -> {:ok, :source}
        other -> {:error, Messages.bad_fail_on_message(other)}
      end
    end

    defp select(igniter, integrations) do
      Names.select(
        integrations,
        igniter.args.positional[:integrations],
        igniter.args.options[:all],
        :diff
      )
    end

    defp check_source(igniter, selected) do
      if igniter.args.options[:source] && (igniter.args.options[:all] || length(selected) != 1),
        do: {:error, Messages.source_needs_one_message()},
        else: :ok
    end

    defp diff(igniter, {key, entry}, fail_on) do
      spec_path = Names.spec_path(key)

      with {:ok, igniter, current} <- read_pruned(igniter, key, spec_path),
           {:ok, igniter, result} <- reprune(igniter, key, entry, current) do
        changes = Drift.compare(current, result.pruned, result.merge)
        source_state = source_state(entry, result.sha256)

        report =
          Messages.report(%{
            key: key,
            source: result.source,
            changes: changes,
            unlisted: Selection.unlisted(result.operations, result.rule),
            source_state: source_state,
            entry_source?: result.source == Config.source_label(Config.source(entry) || ""),
            stale: result.stale_overrides,
            strict: strict(fail_on, current, result)
          })
          |> Kernel.<>(split_advice(key, Reprune.splits(result, current)))

        if fails?(changes, result.stale_overrides, source_state, fail_on),
          do: Igniter.add_issue(igniter, report),
          else: Igniter.add_notice(igniter, report)
      else
        {:halt, message} -> Igniter.add_issue(igniter, message)
      end
    end

    defp read_pruned(igniter, key, spec_path) do
      igniter = Igniter.include_existing_file(igniter, spec_path)

      with true <- Igniter.exists?(igniter, spec_path) or :missing,
           {:ok, bytes} <- Content.read(igniter, spec_path),
           {:ok, spec} <- Loader.decode(bytes, :yaml) do
        {:ok, igniter, spec}
      else
        :missing -> {:halt, Messages.missing_spec_message(key, spec_path)}
        {:error, reason} -> {:halt, Messages.failed_to_parse_message(spec_path, reason)}
      end
    end

    defp reprune(igniter, key, entry, current) do
      opts = [
        source: igniter.args.options[:source],
        current: current,
        registry: igniter.assigns[:hearth_registry]
      ]

      case Reprune.run(igniter, entry, opts) do
        {:ok, igniter, result} ->
          {:ok, igniter, result}

        {:error, source, reason} ->
          {:halt,
           IntegrationMessages.reprune_message(
             :diff,
             key,
             source,
             reason,
             igniter.assigns[:hearth_registry]
           )}
      end
    end

    # Igniter prints only the issues when there are any, so the advice
    # rides in the report.
    defp split_advice(_key, []), do: ""
    defp split_advice(key, splits), do: "\n" <> IntegrationMessages.split_warning(key, splits)

    defp source_state(entry, sha256) do
      case entry[:source_sha256] do
        nil -> nil
        ^sha256 -> :unchanged
        recorded when is_list(recorded) and is_list(sha256) -> changed_sources(recorded, sha256)
        _other -> :changed
      end
    end

    # `sources:` — the keys whose checksum differs from the recorded one,
    # a source added or removed since included.
    defp changed_sources(recorded, sha256) do
      keys = Enum.uniq(Keyword.keys(sha256) ++ Keyword.keys(recorded))

      case Enum.filter(keys, &(recorded[&1] != sha256[&1])) do
        [] -> :unchanged
        keys -> {:changed, keys}
      end
    end

    defp strict(:source, current, result) do
      {docs, unlisted?} = DriftDocs.compare(current, result.pruned, result.merge)
      %{docs: docs, unlisted?: unlisted?}
    end

    defp strict(_fail_on, _current, _result), do: nil

    # `:any` fails on drift or stale overrides, `:drift` on drift only,
    # `:breaking` on breaking drift only, `:source` on what `:any` does
    # and on a source that isn't the recorded one.
    defp fails?(changes, stale, _source_state, :any), do: changes != [] or stale != []
    defp fails?(changes, _stale, _source_state, :drift), do: changes != []
    defp fails?(changes, _stale, _source_state, :breaking), do: Drift.breaking?(changes)

    defp fails?(changes, stale, source_state, :source),
      do: source_state != :unchanged or fails?(changes, stale, source_state, :any)
  end
else
  defmodule Mix.Tasks.Hearth.Diff do
    @shortdoc "#{Mix.Tasks.Hearth.Diff.Docs.short_doc()} | Install `igniter` to use"

    @moduledoc Mix.Tasks.Hearth.Diff.Docs.long_doc()

    use Mix.Task

    def run(_argv) do
      Mix.shell().error("""
      The task 'hearth.diff' requires igniter. Please install igniter and try again.

      For more information, see: https://hexdocs.pm/igniter/readme.html#installation
      """)

      exit({:shutdown, 1})
    end
  end
end
