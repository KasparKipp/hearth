defmodule Hearth.Spec.Drift.DocsTest do
  use ExUnit.Case, async: true

  alias Hearth.Spec.Drift.Docs

  defp schemas(schemas), do: %{"components" => %{"schemas" => schemas}}

  defp operation(op), do: %{"paths" => %{"/pets" => %{"get" => op}}}

  defp lines(old, new, merge \\ []) do
    {changes, _unlisted?} = Docs.compare(old, new, merge)
    Enum.map(changes, &{&1.subject, &1.field, &1.old, &1.new})
  end

  defp unlisted?(old, new), do: old |> Docs.compare(new) |> elem(1)

  test "nothing changed" do
    spec = schemas(%{"Pet" => %{"description" => "A pet."}})
    assert lines(spec, spec) == []
  end

  test "a property's description, nested" do
    text = fn description ->
      schemas(%{
        "Message" => %{
          "properties" => %{
            "parts" => %{
              "items" => %{"properties" => %{"text" => %{"description" => description}}}
            }
          }
        }
      })
    end

    assert lines(text.("Max 40 bytes."), text.("Max 100 bytes.")) ==
             [{"Message.parts[].text", "description", "Max 40 bytes.", "Max 100 bytes."}]
  end

  test "properties named like documentation keys are shape" do
    named = fn type ->
      schemas(%{"Page" => %{"properties" => %{"title" => %{"type" => type}}}})
    end

    assert lines(named.("string"), named.("integer")) == []
  end

  test "data that looks like documentation is ignored" do
    default = fn title -> schemas(%{"Page" => %{"default" => %{"title" => title}}}) end
    assert lines(default.("a"), default.("b")) == []
  end

  test "documentation added and removed, and deprecation" do
    old = schemas(%{"Pet" => %{"description" => "A pet."}})
    new = schemas(%{"Pet" => %{"summary" => "Pet", "deprecated" => true}})

    assert lines(old, new) == [
             {"Pet", "deprecated", nil, true},
             {"Pet", "description", "A pet.", nil},
             {"Pet", "summary", nil, "Pet"}
           ]
  end

  test "a schema only one side has is drift, not documentation" do
    new = schemas(%{"Pet" => %{"description" => "A pet."}})
    assert lines(schemas(%{}), new) == []
    assert lines(new, schemas(%{})) == []
  end

  test "operations: parameters by name, request body, responses, inline schemas" do
    op = fn text, params ->
      body = %{
        "description" => text,
        "content" => %{
          "application/json" => %{
            "schema" => %{"properties" => %{"id" => %{"description" => text}}}
          }
        }
      }

      operation(%{
        "summary" => text,
        "parameters" => params,
        "requestBody" => body,
        "responses" => %{"200" => body}
      })
    end

    limit = &%{"name" => "limit", "in" => "query", "description" => &1}
    other = %{"name" => "other", "in" => "header"}

    changes = lines(op.("old", [limit.("old")]), op.("new", [other, limit.("new")]))

    assert Enum.map(changes, &elem(&1, 0)) == [
             "get /pets",
             "get /pets: query parameter limit",
             "get /pets: request body",
             "get /pets: request body application/json schema.id",
             "get /pets: response 200",
             "get /pets: response 200 application/json schema.id"
           ]

    assert Enum.all?(changes, &match?({_, _, "old", "new"}, &1))
  end

  test "info, tags and shared components" do
    spec = fn text ->
      %{
        "info" => %{"title" => "Pets", "version" => text},
        "tags" => [%{"name" => "pets", "description" => text}],
        "components" => %{"responses" => %{"NotFound" => %{"description" => text}}}
      }
    end

    assert lines(spec.("a"), spec.("b")) == [
             {"info", "version", "a", "b"},
             {"tag pets", "description", "a", "b"},
             {"responses/NotFound", "description", "a", "b"}
           ]
  end

  test "a `sources:` copy is compared with the plain schema it split from or joined" do
    plain = schemas(%{"Pet" => %{"description" => "old"}})
    copy = schemas(%{"items_Pet" => %{"description" => "new"}})

    assert lines(plain, copy, keys: [:items], splits: [{"schemas", "Pet"}]) ==
             [{"items_Pet", "description", "old", "new"}]

    assert lines(copy, plain, keys: [:items], splits: []) ==
             [{"items_Pet", "description", "new", "old"}]
  end

  test "every kind of nested schema and header" do
    text = fn text ->
      described = %{"description" => text}

      Map.merge(
        operation(%{
          "responses" => %{"200" => %{"headers" => %{"X-Rate" => described}}}
        }),
        schemas(%{
          "Pet" => %{
            "allOf" => [%{}, described],
            "oneOf" => [described],
            "anyOf" => [described],
            "additionalProperties" => described,
            "not" => described
          }
        })
      )
    end

    assert "old" |> text.() |> lines(text.("new")) |> Enum.map(&elem(&1, 0)) == [
             "get /pets: response 200 header X-Rate",
             "Pet{}",
             "Pet.allOf[1]",
             "Pet.anyOf[0]",
             "Pet not",
             "Pet.oneOf[0]"
           ]
  end

  test "a path's own docs and parameters" do
    spec = fn text ->
      %{
        "paths" => %{
          "/pets" => %{
            "summary" => text,
            "parameters" => [%{"name" => "id", "in" => "path", "description" => text}]
          }
        }
      }
    end

    assert lines(spec.("old"), spec.("new")) == [
             {"/pets", "summary", "old", "new"},
             {"/pets: path parameter id", "description", "old", "new"}
           ]
  end

  test "every documentation field" do
    fields = ~w(deprecated description example examples externalDocs summary title)
    spec = fn value -> schemas(%{"Pet" => Map.new(fields, &{&1, value})}) end

    assert "old" |> spec.() |> lines(spec.("new")) |> Enum.map(&elem(&1, 1)) == fields
  end

  test "names that read alike don't mix" do
    spec = fn version ->
      Map.put(
        schemas(%{
          "info" => %{"description" => "Server info."},
          "a" => %{"properties" => %{"b" => %{"description" => "property"}}},
          "a.b" => %{"description" => "schema"}
        }),
        "info",
        %{"version" => version}
      )
    end

    assert lines(spec.("1"), spec.("1")) == []
    assert lines(spec.("1"), spec.("2")) == [{"info", "version", "1", "2"}]
  end

  describe "changes it doesn't list" do
    defp spec(info, server) do
      Map.merge(
        schemas(%{"Pet" => %{"description" => info, "x-order" => 1}}),
        %{"info" => %{"version" => info}, "servers" => [%{"url" => server}]}
      )
    end

    test "are flagged beside the ones it does" do
      assert unlisted?(spec("1", "https://a.test"), spec("2", "https://b.test"))
      assert unlisted?(spec("1", "https://a.test"), spec("1", "https://b.test"))
    end

    test "aren't there when documentation is all that changed" do
      refute unlisted?(spec("1", "https://a.test"), spec("2", "https://a.test"))
      refute unlisted?(spec("1", "https://a.test"), spec("1", "https://a.test"))
    end

    test "include documentation in places it doesn't walk" do
      server = fn text -> %{"servers" => [%{"url" => "/", "description" => text}]} end
      assert unlisted?(server.("Live"), server.("Demo"))
    end
  end

  test "malformed nodes don't crash it" do
    named = fn text -> %{"name" => %{"a" => 1}, "in" => "query", "description" => text} end

    assert [{~s|tag %{"a" => 1}|, "description", "x", "y"}, {parameter, _, _, _}] =
             lines(
               Map.put(operation(%{"parameters" => [named.("x")]}), "tags", [named.("x")]),
               Map.put(operation(%{"parameters" => [named.("y")]}), "tags", [named.("y")])
             )

    assert parameter =~ "query parameter"

    odd = operation(%{"parameters" => nil, "responses" => [], "requestBody" => "x"})
    assert lines(odd, operation(%{"parameters" => [1]})) == []
    assert lines(%{}, %{"info" => nil, "tags" => %{}, "paths" => %{"/x" => nil}}) == []
  end

  describe "format/1" do
    defp format(old, new),
      do: Docs.format(%{subject: "Pet", field: "description", old: old, new: new})

    test "old and new text" do
      assert format("Max 40.", "Max 100.") == """
             ~ Pet: description
                 - Max 40.
                 + Max 100.\
             """
    end

    test "only the changed lines of a long text" do
      assert format("Intro.\nMax 40.\nOutro.", "Intro.\nMax 100.\nOutro.") == """
             ~ Pet: description
                 - Max 40.
                 + Max 100.\
             """
    end

    test "values that differ only in type or whitespace are quoted" do
      assert format("1", 1) == ~s|~ Pet: description\n    - "1"\n    + 1|

      assert format("A pet.\n", "A pet.") ==
               ~S|~ Pet: description| <>
                 "\n" <> ~S|    - "A pet.\n"| <> "\n" <> ~S|    + "A pet."|
    end

    test "added, and values that aren't text" do
      assert format(nil, %{"id" => 1}) == "~ Pet: description\n    + {\"id\":1}"
      assert format(true, nil) == "~ Pet: description\n    - true"
    end
  end
end
