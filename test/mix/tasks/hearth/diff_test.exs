defmodule Mix.Tasks.Hearth.DiffTest do
  use ExUnit.Case, async: true

  import Igniter.Test, except: [diff: 1, diff: 2]

  # A small spec, varied per test. pets: listPets, createPets, showPet.
  defp spec(changes \\ []) do
    list_params =
      cond do
        max = changes[:limit_max] ->
          [
            %{
              "name" => "limit",
              "in" => "query",
              "schema" => %{"type" => "string", "maxLength" => max}
            }
          ]

        changes[:limit_param] ->
          [%{"name" => "limit", "in" => "query"}]

        true ->
          []
      end

    pet_props =
      Map.merge(
        %{"name" => %{"type" => "string"}},
        if(changes[:pet_age], do: %{"age" => %{"type" => "integer"}}, else: %{})
      )

    list_id = changes[:list_id] || "listPets"

    paths =
      %{
        "/pets" => %{
          "get" => %{"operationId" => list_id, "tags" => ["pets"], "parameters" => list_params},
          "post" => %{"operationId" => "createPets", "tags" => ["pets"]}
        },
        "/pets/{id}" => %{
          "get" => %{
            "operationId" => "showPet",
            "tags" => ["pets"],
            "responses" => %{
              "200" => %{
                "description" => "ok",
                "content" => %{
                  "application/json" => %{"schema" => %{"$ref" => "#/components/schemas/Pet"}}
                }
              }
            }
          }
        }
      }
      |> then(fn paths ->
        if changes[:drop_show], do: Map.delete(paths, "/pets/{id}"), else: paths
      end)
      |> then(fn paths ->
        if changes[:search],
          do:
            put_in(paths["/pets/search"], %{
              "get" => %{"operationId" => "searchPets", "tags" => ["pets"]}
            }),
          else: paths
      end)

    JSON.encode!(%{
      "openapi" => "3.0.0",
      "info" => %{"title" => "Pets", "version" => "1.0"},
      "servers" => [%{"url" => "https://api.example.com"}],
      "paths" => paths,
      "components" => %{"schemas" => %{"Pet" => %{"type" => "object", "properties" => pet_props}}}
    })
  end

  defp gen(tag_args \\ []) do
    test_project(files: %{"priv/specs/pets.json" => spec()})
    |> Igniter.compose_task(
      "hearth.gen",
      ["priv/specs/pets.json", "--integration", "Pets"] ++ tag_args
    )
    |> apply_igniter!()
  end

  defp put_source(igniter, content, path \\ "priv/specs/pets.json") do
    igniter
    |> Igniter.create_new_file(path, content, on_exists: :overwrite)
    |> apply_igniter!()
  end

  defp diff(igniter, argv \\ ["pets"]), do: Igniter.compose_task(igniter, "hearth.diff", argv)

  defp issue_text(igniter), do: Enum.join(igniter.issues, "\n\n")
  defp notice_text(igniter), do: Enum.join(igniter.notices, "\n\n")

  describe "no drift" do
    test "reports no drift and writes nothing" do
      igniter = gen() |> diff()

      assert igniter.issues == []
      assert notice_text(igniter) =~ "pets: no drift against priv/specs/pets.json"
      assert notice_text(igniter) =~ "unchanged since the last gen or sync"
      assert_unchanged(igniter)
    end
  end

  describe "drift" do
    test "an additive change is an issue listing each change" do
      igniter = gen() |> put_source(spec(limit_param: true, pet_age: true)) |> diff()

      text = issue_text(igniter)
      assert text =~ "pets has drifted from priv/specs/pets.json"
      assert text =~ "changed since the last gen or sync"
      assert text =~ "~ get /pets (listPets): query parameter limit added"
      assert text =~ "~ Pet: property age added"
      refute text =~ "[breaking]"
      assert text =~ "2 changes, none breaking"
      assert text =~ "mix hearth.regen pets --sync"
      assert_unchanged(igniter)
    end

    test "a breaking change is marked" do
      igniter = gen() |> put_source(spec(drop_show: true)) |> diff()

      assert issue_text(igniter) =~ "- get /pets/{id} (showPet)  [breaking]"
      # Pet is only reachable from showPet, so it leaves the pruned spec too.
      assert issue_text(igniter) =~ "- Pet  [breaking]"
      assert issue_text(igniter) =~ "2 changes (2 breaking)"
    end

    test "a request parameter that accepts less is breaking" do
      igniter =
        test_project(files: %{"priv/specs/pets.json" => spec(limit_max: 100)})
        |> Igniter.compose_task("hearth.gen", ["priv/specs/pets.json", "--integration", "Pets"])
        |> apply_igniter!()
        |> put_source(spec(limit_max: 10))
        |> diff()

      assert issue_text(igniter) =~
               "~ get /pets (listPets): query parameter limit: maxLength 100 → 10  [breaking]"

      assert issue_text(igniter) =~ "1 change (1 breaking)"
    end

    test "--fail-on breaking leaves additive drift as a notice" do
      igniter =
        gen()
        |> put_source(spec(limit_param: true))
        |> diff(["pets", "--fail-on", "breaking"])

      assert igniter.issues == []
      assert notice_text(igniter) =~ "query parameter limit added"
    end

    test "--fail-on breaking still fails on breaking drift" do
      igniter =
        gen() |> put_source(spec(drop_show: true)) |> diff(["pets", "--fail-on", "breaking"])

      assert issue_text(igniter) =~ "[breaking]"
    end

    test "--fail-on drift still fails on additive drift" do
      igniter =
        gen() |> put_source(spec(limit_param: true)) |> diff(["pets", "--fail-on", "drift"])

      assert issue_text(igniter) =~ "query parameter limit added"
    end

    test "rejects an unknown --fail-on" do
      igniter = gen() |> diff(["pets", "--fail-on", "sometimes"])

      assert issue_text(igniter) =~ "--fail-on"
      assert issue_text(igniter) =~ "`any`, `drift`, `breaking` or `source`"
    end

    test "an unsynced tags: edit shows up as drift" do
      igniter = gen(["--tag", "pets:listPets"]) |> Igniter.include_existing_file(".hearth.exs")

      exs =
        igniter
        |> then(&Rewrite.source!(&1.rewrite, ".hearth.exs"))
        |> Rewrite.Source.get(:content)
        |> String.replace(
          ~s|include: ["listPets"], exclude: ["createPets", "showPet"]|,
          ~s|include: ["listPets", "createPets"], exclude: ["showPet"]|
        )

      igniter = igniter |> put_source(exs, ".hearth.exs") |> diff()

      assert issue_text(igniter) =~ "+ post /pets (createPets)"
      assert issue_text(igniter) =~ "unchanged since the last gen or sync"
      assert issue_text(igniter) =~ "or from a Hearth upgrade"
    end
  end

  describe "--fail-on source" do
    @source_argv ["pets", "--fail-on", "source"]

    # `spec/1` with a change made to the decoded spec.
    defp edited(fun, changes \\ []),
      do: changes |> spec() |> JSON.decode!() |> fun.() |> JSON.encode!()

    defp described(text) do
      edited(
        &put_in(
          &1,
          ["components", "schemas", "Pet", "properties", "name", "description"],
          text
        )
      )
    end

    defp without_checksum(igniter) do
      exs =
        igniter
        |> Igniter.include_existing_file(".hearth.exs")
        |> then(&Rewrite.source!(&1.rewrite, ".hearth.exs"))
        |> Rewrite.Source.get(:content)
        |> String.replace(~r/\s*source_sha256: "[0-9a-f]+",?/, "")

      put_source(igniter, exs, ".hearth.exs")
    end

    defp sync(igniter) do
      igniter |> Igniter.compose_task("hearth.regen", ["pets", "--sync"]) |> apply_igniter!()
    end

    test "passes when the source is unchanged" do
      igniter = gen() |> diff(@source_argv)

      assert igniter.issues == []
      assert notice_text(igniter) =~ "pets: no drift against priv/specs/pets.json."
      refute notice_text(igniter) =~ "pruned spec"
      refute notice_text(igniter) =~ "--sync"
      assert_unchanged(igniter)
    end

    test "fails on a description-only change, with the old and new text" do
      igniter =
        test_project(files: %{"priv/specs/pets.json" => described("Maximum length is 40 bytes.")})
        |> Igniter.compose_task("hearth.gen", ["priv/specs/pets.json", "--integration", "Pets"])
        |> apply_igniter!()
        |> put_source(described("Maximum length is 100 bytes."))

      text = igniter |> diff(@source_argv) |> issue_text()

      assert text =~ "pets: no drift against priv/specs/pets.json, but the source changed."

      assert text =~ """
             Documentation:
               ~ Pet.name: description
                   - Maximum length is 40 bytes.
                   + Maximum length is 100 bytes.
             """

      assert text =~ "Accept it with:\n\n  mix hearth.regen pets --sync"

      for fail_on <- ~w(any drift breaking) do
        other = diff(igniter, ["pets", "--fail-on", fail_on])
        assert other.issues == []
        refute notice_text(other) =~ "Documentation:"
      end
    end

    test "fails on a new operation `tags:` doesn't select, listing it" do
      igniter =
        gen(["--tag", "pets:listPets"]) |> put_source(spec(search: true)) |> diff(@source_argv)

      assert issue_text(igniter) =~ "get /pets/search (searchPets)"
      assert issue_text(igniter) =~ "Nothing in the pruned spec changed"
    end

    test "fails on a new operation under a `:none` tag" do
      store = fn paths ->
        edited(fn spec ->
          Enum.reduce(paths, spec, fn path, spec ->
            put_in(spec, ["paths", path], %{"get" => %{"tags" => ["store"]}})
          end)
        end)
      end

      igniter =
        test_project(files: %{"priv/specs/pets.json" => store.(["/orders"])})
        |> Igniter.compose_task(
          "hearth.gen",
          ["priv/specs/pets.json", "--integration", "Pets", "--tag", "pets"]
        )
        |> apply_igniter!()
        |> put_source(store.(["/orders", "/refunds"]))

      assert diff(igniter).issues == []
      assert igniter |> diff(@source_argv) |> issue_text() =~ "Nothing in the pruned spec changed"
    end

    test "says so when the pruned spec changed in a part it doesn't list" do
      moved = &put_in(&1, ["servers"], [%{"url" => "https://api2.example.com"}])
      versioned = &put_in(&1, ["info", "version"], "2.0")

      alone = gen() |> put_source(edited(moved)) |> diff(@source_argv) |> issue_text()
      assert alone =~ "in a part this report doesn't list"
      refute alone =~ "Nothing in the pruned spec changed"

      beside =
        gen() |> put_source(edited(&versioned.(moved.(&1)))) |> diff(@source_argv) |> issue_text()

      assert beside =~ "~ info: version"
      assert beside =~ "in a part this report doesn't list"

      listed = gen() |> put_source(edited(versioned)) |> diff(@source_argv) |> issue_text()
      refute listed =~ "in a part this report doesn't list"
    end

    test "fails on an override that matches nothing, as `any` does" do
      igniter = gen() |> Igniter.include_existing_file(".hearth.exs")

      exs =
        igniter
        |> then(&Rewrite.source!(&1.rewrite, ".hearth.exs"))
        |> Rewrite.Source.get(:content)
        |> String.replace(
          ~s|source: "priv/specs/pets.json"|,
          ~s|source: "priv/specs/pets.json",\n      overrides: [tags: [Gone: ["/gone*"]]]|
        )

      text = igniter |> put_source(exs, ".hearth.exs") |> diff(@source_argv) |> issue_text()
      assert text =~ "no drift against priv/specs/pets.json, but 1 override matches nothing."
    end

    test "still fails on drift, and lists documentation beside it" do
      igniter =
        gen()
        |> put_source(edited(&put_in(&1, ["info", "version"], "2.0"), pet_age: true))
        |> diff(@source_argv)

      text = issue_text(igniter)
      assert text =~ "pets has drifted"
      assert text =~ "~ Pet: property age added"
      assert text =~ "~ info: version\n      - 1.0\n      + 2.0"
      assert text =~ "1 change, none breaking. Apply them with:"
      refute text =~ "Accept it with"
    end

    test "fails without a recorded checksum" do
      igniter = gen() |> without_checksum()

      assert diff(igniter).issues == []

      text = igniter |> diff(@source_argv) |> issue_text()
      assert text =~ "no `source_sha256`"
      assert text =~ "mix hearth.regen pets --sync"

      assert (igniter |> sync() |> diff(@source_argv)).issues == []
    end

    test "--sync accepts the change" do
      changed = gen() |> put_source(described("A name."))
      synced = Igniter.compose_task(changed, "hearth.regen", ["pets", "--sync"])

      assert notice_text(synced) =~ "No drift: only documentation"
      refute notice_text(synced) =~ "already matched"

      synced = apply_igniter!(synced)
      assert diff(synced, @source_argv).issues == []

      again = Igniter.compose_task(synced, "hearth.regen", ["pets", "--sync"])
      assert notice_text(again) =~ "No changes: the pruned spec already matched."
    end

    test "with --source, a candidate that differs from the recorded source fails" do
      igniter =
        gen()
        |> put_source(described("A name."), "priv/specs/pets-v2.json")
        |> put_source(spec(), "priv/specs/same.json")

      text =
        igniter |> diff(@source_argv ++ ["--source", "priv/specs/pets-v2.json"]) |> issue_text()

      assert text =~ "no drift against priv/specs/pets-v2.json, but it isn't the recorded source."
      assert text =~ "To accept it, point `source:` at priv/specs/pets-v2.json"

      assert diff(igniter, @source_argv ++ ["--source", "priv/specs/same.json"]).issues == []
    end
  end

  describe "an upstream operationId rename" do
    test "is drift with a call-site hint, not breaking" do
      igniter = gen() |> put_source(spec(list_id: "listAllPets")) |> diff()

      text = issue_text(igniter)

      assert text =~
               "~ get /pets (listPets): renamed to listAllPets — call sites: list_pets → list_all_pets"

      refute text =~ "[breaking]"
    end

    test "under a partly selected tag is still a rename, not a removal" do
      igniter =
        gen(["--tag", "pets:listPets"]) |> put_source(spec(list_id: "listAllPets")) |> diff()

      text = issue_text(igniter)
      assert text =~ "renamed to listAllPets"
      refute text =~ "- get /pets"
      refute text =~ "not selected by `tags:`"
    end

    test "passes --fail-on breaking" do
      igniter =
        gen(["--tag", "pets:listPets"])
        |> put_source(spec(list_id: "listAllPets"))
        |> diff(["pets", "--fail-on", "breaking"])

      assert igniter.issues == []
      assert notice_text(igniter) =~ "renamed to listAllPets"
    end
  end

  describe "new upstream operations tags: doesn't select" do
    test "are listed, without failing" do
      igniter = gen(["--tag", "pets:listPets"]) |> put_source(spec(search: true)) |> diff()

      assert igniter.issues == []
      assert notice_text(igniter) =~ "not selected by `tags:`"
      assert notice_text(igniter) =~ "get /pets/search (searchPets)"
    end

    test "under an :all tag they are drift" do
      igniter = gen() |> put_source(spec(search: true)) |> diff()

      assert issue_text(igniter) =~ "+ get /pets/search (searchPets)"
    end
  end

  describe "--source" do
    test "compares against another spec, leaving .hearth.exs alone" do
      igniter =
        gen()
        |> put_source(spec(pet_age: true), "priv/specs/pets-v2.json")
        |> diff(["pets", "--source", "priv/specs/pets-v2.json"])

      text = issue_text(igniter)
      assert text =~ "pets has drifted from priv/specs/pets-v2.json"
      assert text =~ "~ Pet: property age added"
      assert text =~ "point `source:` at priv/specs/pets-v2.json"
      assert text =~ "differs from the source recorded at the last gen or sync"
      assert_unchanged(igniter)
    end

    test "needs exactly one integration" do
      igniter = gen() |> diff(["--all", "--source", "priv/specs/pets-v2.json"])

      assert issue_text(igniter) =~ "--source"
    end
  end

  describe "remote sources" do
    test "a .hearth.exs registry shortcut is re-fetched on every run, so a moved `latest` is drift" do
      igniter = gen()

      exs =
        igniter
        |> Igniter.include_existing_file(".hearth.exs")
        |> then(&Rewrite.source!(&1.rewrite, ".hearth.exs"))
        |> Rewrite.Source.get(:content)
        |> String.replace(~s|source: "priv/specs/pets.json"|, ~s|source: "pets@latest"|)
        |> String.replace(
          "[\n  integrations:",
          ~s|[\n  registry: %{"pets" => %{"latest" => "https://pets.test/openapi.json"}},\n  integrations:|
        )

      igniter = put_source(igniter, exs, ".hearth.exs")

      same = igniter |> Igniter.assign(:hearth_fetch, fn _ -> {:ok, spec()} end) |> diff()
      assert notice_text(same) =~ "pets: no drift against pets@latest"

      moved =
        igniter |> Igniter.assign(:hearth_fetch, fn _ -> {:ok, spec(pet_age: true)} end) |> diff()

      assert issue_text(moved) =~ "~ Pet: property age added"
    end

    test "--source takes a URL" do
      igniter =
        gen()
        |> Igniter.assign(:hearth_fetch, fn "https://pets.test/v2.json" ->
          {:ok, spec(pet_age: true)}
        end)
        |> diff(["pets", "--source", "https://pets.test/v2.json"])

      assert issue_text(igniter) =~ "pets has drifted from https://pets.test/v2.json"
    end
  end

  describe "build:" do
    # gen's entry with `build:` added; the `:hearth_build` stub stands
    # in for the Mix task.
    defp with_build(igniter, build, runner) do
      exs =
        igniter
        |> Igniter.include_existing_file(".hearth.exs")
        |> then(&Rewrite.source!(&1.rewrite, ".hearth.exs"))
        |> Rewrite.Source.get(:content)
        |> String.replace(
          ~s|source: "priv/specs/pets.json"|,
          ~s|source: "priv/specs/pets.json",\n      build: #{inspect(build)}|
        )

      igniter |> put_source(exs, ".hearth.exs") |> Igniter.assign(:hearth_build, runner)
    end

    test "runs before the source is read, so diff compares what it built" do
      igniter =
        gen()
        |> with_build("pets.spec --strict", fn igniter, "pets.spec", ["--strict"] ->
          {:ok,
           Igniter.create_new_file(igniter, "priv/specs/pets.json", spec(pet_age: true),
             on_exists: :overwrite
           )}
        end)
        |> diff()

      assert issue_text(igniter) =~ "~ Pet: property age added"
      assert issue_text(igniter) =~ "The source changed since the last gen or sync."
    end

    test "a failing build halts with its message, before anything is compared" do
      igniter =
        gen()
        |> with_build("pets.spec", fn _igniter, "pets.spec", [] ->
          {:error, "pets.wsdl has no <types> section"}
        end)
        |> diff()

      text = issue_text(igniter)
      assert text =~ "hearth.diff: pets: `build:` ran `mix pets.spec`, which failed"
      assert text =~ "pets.wsdl has no <types> section"
      refute text =~ "drifted"
    end

    test "--source skips it: the other spec is compared as it is" do
      igniter =
        gen()
        |> with_build("pets.spec", fn _, _, _ -> flunk("build: ran under --source") end)
        |> put_source(spec(pet_age: true), "priv/specs/pets-v2.json")
        |> diff(["pets", "--source", "priv/specs/pets-v2.json"])

      assert issue_text(igniter) =~ "~ Pet: property age added"
    end
  end

  describe "docs" do
    test "long_doc covers stale overrides and --fail-on drift" do
      doc = Mix.Tasks.Hearth.Diff.Docs.long_doc()

      assert doc =~ "--fail-on any|drift|breaking|source"
      assert doc =~ "`source` fails on everything `any` does"
      assert doc =~ "`drift` fails on any drift"
      assert doc =~ "overrides that match nothing"
    end
  end

  describe "halts" do
    test "when nothing is named" do
      assert gen() |> diff([]) |> issue_text() =~ "mix hearth.diff stripe"
    end

    test "when the source can't be read" do
      igniter = gen() |> diff(["pets", "--source", "priv/specs/gone.json"])

      assert issue_text(igniter) =~ "priv/specs/gone.json"
      assert issue_text(igniter) =~ "not found"
    end

    test "when another integration's entry is malformed" do
      igniter =
        gen()
        |> Hearth.Config.Project.put_integration(:other, prefix_ids: [prefixes: [cus: "X"]])
        |> apply_igniter!()
        |> diff()

      assert issue_text(igniter) =~ "the entry for other has unknown `prefix_ids:`"
    end

    test "when the pruned spec is missing" do
      igniter =
        gen()
        |> Igniter.rm("priv/hearth/pets.yaml")
        |> apply_igniter!()
        |> diff()

      assert issue_text(igniter) =~ "priv/hearth/pets.yaml"
      assert issue_text(igniter) =~ "mix hearth.regen pets --sync"
    end
  end
end
