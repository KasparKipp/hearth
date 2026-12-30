defmodule Hearth.Spec.Drift.Docs do
  @moduledoc false

  # Compares the documentation in two pruned specs — what
  # `Hearth.Spec.Drift` ignores, and `mix hearth.diff --fail-on source`
  # prints with its old and new text. An API may state a limit only in a
  # `description`, so a caller wants to read those changes.
  #
  # Each spec becomes a list of nodes — `info`, the tags, the operations
  # and the components, each with everything nested in it — plus what's
  # left of the spec without their documentation. A node is matched by
  # its key, its place in the spec; its subject is how that reads
  # (`Pet.owner.name`, `get /pets: query parameter limit`), which two
  # places can share. A node that only a single side has is drift's to
  # report. When what's left differs, something changed that isn't in the
  # list: the second element of `compare/3` says so.
  #
  # `$ref`s aren't followed: a component's docs are listed once, under the
  # component. A `sources:` copy (`items_Pet`) is compared with the plain
  # name it split from or joined (`Hearth.Spec.Drift.Copies`).
  #
  # Pure.

  alias Hearth.Spec.Drift.Copies

  @fields ~w(title summary description deprecated example examples externalDocs)
  @methods ~w(get put post delete options head patch trace)
  @compositions ~w(allOf oneOf anyOf)
  @schemas ~w(items additionalProperties not schema)

  @type change :: %{subject: String.t(), field: String.t(), old: term(), new: term()}

  # `merge` — as for `Hearth.Spec.Drift.compare/3`.
  @spec compare(map(), map(), keyword()) :: {[change()], unlisted? :: boolean()}
  def compare(current, candidate, merge \\ []) do
    {splits, joins} = Copies.pairs(current, candidate, merge)
    {old_nodes, old_rest} = current |> with_copies(splits) |> spec()
    {new_nodes, new_rest} = candidate |> with_copies(joins) |> spec()
    old = Map.new(old_nodes, fn {{key, _subject}, docs} -> {key, docs} end)

    changes =
      for {{key, subject}, new_docs} <- new_nodes,
          old_docs = old[key],
          field <- (Map.keys(old_docs) ++ Map.keys(new_docs)) |> Enum.uniq() |> Enum.sort(),
          old_docs[field] != new_docs[field] do
        %{subject: subject, field: field, old: old_docs[field], new: new_docs[field]}
      end

    {changes, old_rest != new_rest}
  end

  # The subject and field, then the lines that went and came. Lines a
  # long text keeps are left out. Values are JSON when they aren't both
  # text, or when only blank lines would show.
  @spec format(change()) :: String.t()
  def format(%{subject: subject, field: field, old: old, new: new}) do
    text =
      if text?(old) and text?(new), do: line_diff(old, new, &String.split(&1, "\n")), else: []

    changed =
      if Enum.all?(text, fn {_sign, line} -> String.trim(line) == "" end),
        do: line_diff(old, new, &[JSON.encode!(&1)]),
        else: text

    "~ #{subject}: #{field}" <>
      Enum.map_join(changed, fn {sign, line} -> "\n    #{sign} #{line}" end)
  end

  defp text?(value), do: is_nil(value) or is_binary(value)

  defp line_diff(old, new, to_lines) do
    lines = fn value -> if is_nil(value), do: [], else: to_lines.(value) end

    for {kind, lines} <- List.myers_difference(lines.(old), lines.(new)),
        kind != :eq,
        line <- lines,
        do: {if(kind == :del, do: "-", else: "+"), line}
  end

  # Gives a spec the copies the other side has, each with the plain
  # schema's content.
  defp with_copies(spec, pairs) when pairs == %{}, do: spec

  defp with_copies(spec, pairs) do
    schemas = Copies.schemas(spec)
    copies = Map.new(pairs, fn {copy, {_key, plain}} -> {copy, schemas[plain]} end)
    put_in(spec, ["components", "schemas"], Map.merge(schemas, copies))
  end

  # Everything below returns `{nodes, rest}`: the documented nodes, as
  # `{{key, subject}, docs}`, and the value without those docs.

  defp spec(spec) do
    {info, spec} = Map.pop(spec, "info")
    info = if is_map(info), do: [{{["info"], "info"}, info}], else: []

    {tags, tag_rest} =
      each_named(spec["tags"], fn name, tag ->
        node({["tags", name], "tag #{text(name)}"}, tag)
      end)

    {paths, path_rest} = each(spec["paths"], &path_item/2)

    {components, component_rest} =
      each(spec["components"], fn section, entries ->
        each(entries, &node({["components", section, &1], component(section, &1)}, &2))
      end)

    rest =
      Map.merge(spec, %{
        "tags" => tag_rest,
        "paths" => path_rest,
        "components" => component_rest
      })

    {info ++ tags ++ paths ++ components, rest}
  end

  defp component("schemas", name), do: text(name)
  defp component(section, name), do: "#{section}/#{text(name)}"

  defp path_item(path, %{} = item) do
    {operations, shared} = Map.split(item, @methods)
    {shared_nodes, shared_rest} = node({["paths", path], text(path)}, shared)

    {nodes, rest} =
      each(operations, &node({["paths", path, &1], "#{&1} #{text(path)}"}, &2))

    {shared_nodes ++ nodes, Map.merge(shared_rest, rest)}
  end

  defp path_item(_path, item), do: {[], item}

  defp node(at, %{} = node) do
    {docs, rest} = Map.split(node, @fields)
    {nodes, rest} = each(rest, &nested(at, &1, &2))
    {[{at, docs} | nodes], rest}
  end

  defp node(_at, node), do: {[], node}

  # Only the keys that hold documented nodes; a default, an enum or an
  # extension is data, even when it has a `title` of its own.
  defp nested(at, "properties" = key, value), do: named(at, key, value, ".")
  defp nested(at, "content" = key, value), do: named(at, key, value, " ")
  defp nested(at, "headers" = key, value), do: named(at, key, value, " header ")
  defp nested(at, "responses" = key, value), do: named(at, key, value, ": response ")
  defp nested(at, "requestBody" = key, value), do: node(under(at, [key], ": request body"), value)

  defp nested(at, "parameters", value) do
    each_named(value, fn name, param ->
      label = ": #{text(param["in"])} parameter #{text(name)}"
      node(under(at, ["parameters", param["in"], name], label), param)
    end)
  end

  defp nested(at, key, value) when key in @compositions and is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.map(fn {member, i} -> node(under(at, [key, i], ".#{key}[#{i}]"), member) end)
    |> collect()
  end

  defp nested(at, key, value) when key in @schemas,
    do: node(under(at, [key], suffix(key)), value)

  defp nested(_at, _key, value), do: {[], value}

  defp suffix("items"), do: "[]"
  defp suffix("additionalProperties"), do: "{}"
  defp suffix(key), do: " " <> key

  defp named(at, key, value, separator),
    do: each(value, &node(under(at, [key, &1], separator <> text(&1)), &2))

  defp under({key, subject}, more, label), do: {key ++ more, subject <> label}

  # A YAML key or name can be anything.
  defp text(name) when is_binary(name), do: name
  defp text(name), do: inspect(name)

  # A map's entries, in key order.
  defp each(%{} = map, fun) do
    {keys, values} = map |> Enum.sort_by(&elem(&1, 0)) |> Enum.unzip()
    {nodes, rest} = keys |> Enum.zip_with(values, fun) |> collect()
    {nodes, keys |> Enum.zip(rest) |> Map.new()}
  end

  defp each(value, _fun), do: {[], value}

  # A list's `name`d members; others are left as they are.
  defp each_named(list, fun) when is_list(list) do
    list
    |> Enum.map(fn
      %{"name" => name} = member -> fun.(name, member)
      member -> {[], member}
    end)
    |> collect()
  end

  defp each_named(value, _fun), do: {[], value}

  defp collect(results) do
    {nodes, rest} = Enum.unzip(results)
    {Enum.concat(nodes), rest}
  end
end
