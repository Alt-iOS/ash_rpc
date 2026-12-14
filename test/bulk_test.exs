# SPDX-FileCopyrightText: 2025 ash_rpc contributors <https://github.com/ash-project/ash_rpc/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshRpc.BulkTest do
  use ExUnit.Case, async: true

  @profile AshRpc.Test.Profile

  defp run(params), do: AshRpc.run_action(@profile, %AshRpc.Context{}, params)
  defp validate(params), do: AshRpc.validate_action(@profile, %AshRpc.Context{}, params)

  defp titles(data), do: Enum.map(data, & &1["title"])
  defp ids(data), do: Enum.map(data, & &1["id"])

  defp post!(attrs \\ %{}),
    do:
      Ash.create!(
        AshRpc.Test.Post,
        Map.merge(%{title: "Bulk #{System.unique_integer([:positive])}"}, attrs)
      )

  defp paths(errors), do: for(e <- errors, do: {e["type"], e["path"]})

  describe "create" do
    test "creates a record per input and returns them in input order" do
      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "create_posts",
                 "input" => [%{"title" => "One"}, %{"title" => "Two", "viewCount" => 2}],
                 "fields" => ["id", "title", "viewCount"]
               })

      assert titles(data) == ["One", "Two"]
      assert Enum.map(data, & &1["viewCount"]) == [0, 2]
      assert Enum.all?(data, &is_binary(&1["id"]))
    end

    test "an empty list creates nothing" do
      assert %{"success" => true, "data" => []} =
               run(%{"action" => "create_posts", "input" => [], "fields" => ["id"]})
    end

    test "without fields each record comes back as an empty map" do
      assert %{"success" => true, "data" => [%{}, %{}]} =
               run(%{
                 "action" => "create_posts",
                 "input" => [%{"title" => "A"}, %{"title" => "B"}]
               })
    end

    test "an invalid input's errors carry its index at the head of their path" do
      assert %{"success" => false, "errors" => [error]} =
               run(%{
                 "action" => "create_posts",
                 "input" => [%{"title" => "Fine"}, %{"viewCount" => 1}],
                 "fields" => ["id"]
               })

      assert error["type"] == "required"
      assert error["fields"] == ["title"]
      assert error["path"] == [1]
    end

    test "requested metadata is merged into each record" do
      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "create_posts_with_metadata",
                 "input" => [%{"title" => "A"}, %{"title" => "B"}],
                 "fields" => ["title"],
                 "metadataFields" => ["meta1"]
               })

      assert data == [%{"title" => "A", "meta1" => "m1"}, %{"title" => "B", "meta1" => "m1"}]
    end
  end

  describe "update and destroy" do
    test "one input updates every identity's record, returned in identity order" do
      [a, b, c] = for _ <- 1..3, do: post!()

      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "update_posts",
                 "identity" => [c.id, a.id],
                 "input" => %{"viewCount" => 5},
                 "fields" => ["id", "viewCount"]
               })

      assert data == [%{"id" => c.id, "viewCount" => 5}, %{"id" => a.id, "viewCount" => 5}]
      assert Ash.get!(AshRpc.Test.Post, b.id).view_count == 0
    end

    test "a destroy removes every identity's record, and one named twice once" do
      [a, b] = for _ <- 1..2, do: post!()

      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "destroy_posts",
                 "identity" => [b.id, a.id, b.id],
                 "fields" => ["id"]
               })

      assert ids(data) == [b.id, a.id, b.id]
      assert {:error, _} = Ash.get(AshRpc.Test.Post, a.id)
      assert {:error, _} = Ash.get(AshRpc.Test.Post, b.id)
    end

    test "records are looked up by the entrypoint's identities" do
      [a, b] =
        for n <- 1..2, do: post!(%{slug: "bulk-#{n}-#{System.unique_integer([:positive])}"})

      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "update_posts_by_slug",
                 "identity" => [%{"slug" => b.slug}, %{"slug" => a.slug}],
                 "input" => %{"title" => "By slug"},
                 "fields" => ["id", "title"]
               })

      assert data == [
               %{"id" => b.id, "title" => "By slug"},
               %{"id" => a.id, "title" => "By slug"}
             ]
    end

    test "an identity the data layer matches in another case finds its record" do
      [a, b] =
        for n <- 1..2, do: post!(%{handle: "cased-#{n}-#{System.unique_integer([:positive])}"})

      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "update_posts_by_handle",
                 "identity" => [
                   %{"handle" => String.upcase(to_string(b.handle))},
                   %{"handle" => to_string(a.handle)}
                 ],
                 "input" => %{"title" => "By slug"},
                 "fields" => ["id"]
               })

      assert data == [%{"id" => b.id}, %{"id" => a.id}]
    end

    test "an identity matching no record is not_found at its index" do
      post = post!()

      assert %{"success" => false, "errors" => errors} =
               run(%{
                 "action" => "update_posts",
                 "identity" => [post.id, Ash.UUID.generate()],
                 "input" => %{"viewCount" => 1}
               })

      assert paths(errors) == [{"not_found", [1]}]
    end

    test "a record the read action hides is not_found at its index" do
      [unseen, seen] = [post!(), post!(%{view_count: 3})]

      assert %{"success" => false, "errors" => errors} =
               run(%{
                 "action" => "update_posts_scoped",
                 "identity" => [unseen.id, seen.id],
                 "input" => %{"title" => "Seen"}
               })

      assert paths(errors) == [{"not_found", [1]}]
    end

    test "an error about one record has its identity's index at the head of its path" do
      [unseen, seen, other] = [post!(), post!(%{view_count: 1}), post!(%{view_count: 2})]

      assert %{"success" => false, "errors" => errors} =
               run(%{
                 "action" => "retitle_posts",
                 "identity" => [seen.id, seen.id, unseen.id, other.id],
                 "input" => %{"title" => "Retitled"}
               })

      assert paths(errors) == [{"invalid_attribute", [0]}, {"invalid_attribute", [3]}]
    end

    test "an error in the shared input is reported for each record" do
      [a, b] = for _ <- 1..2, do: post!()

      assert %{"success" => false, "errors" => errors} =
               run(%{
                 "action" => "update_posts",
                 "identity" => [a.id, b.id],
                 "input" => %{"title" => nil}
               })

      assert paths(errors) == [{"required", [0]}, {"required", [1]}]
    end

    test "requested metadata is merged into each record" do
      [a, b] = for _ <- 1..2, do: post!()

      assert %{"success" => true, "data" => data} =
               run(%{
                 "action" => "update_posts_with_metadata",
                 "identity" => [a.id, b.id],
                 "input" => %{"title" => "M"},
                 "fields" => ["title"],
                 "metadataFields" => ["meta1"]
               })

      assert data == [%{"title" => "M", "meta1" => "m1"}, %{"title" => "M", "meta1" => "m1"}]
    end

    test "without fields each record comes back as an empty map, and no identity changes nothing" do
      [a, b] = for _ <- 1..2, do: post!()

      assert %{"success" => true, "data" => [%{}, %{}]} =
               run(%{"action" => "update_posts", "identity" => [a.id, b.id], "input" => %{}})

      assert %{"success" => true, "data" => []} =
               run(%{"action" => "destroy_posts", "identity" => [], "fields" => ["id"]})
    end
  end

  describe "identity shape" do
    test "identity that isn't a list is invalid_identity" do
      assert %{"success" => false, "errors" => [error]} =
               run(%{"action" => "update_posts", "identity" => "abc", "input" => %{}})

      assert {error["type"], error["path"]} == {"invalid_identity", ["identity"]}
      assert error["message"] == "Identity must be a list of identities"
    end

    test "every entry that isn't one of the entrypoint's identities is invalid at its index" do
      assert %{"success" => false, "errors" => errors} =
               run(%{
                 "action" => "update_posts_by_slug",
                 "identity" => [%{"title" => "x"}, %{"slug" => "fine"}, nil],
                 "input" => %{}
               })

      assert paths(errors) == [
               {"invalid_identity", [0, "identity"]},
               {"missing_identity", [2, "identity"]}
             ]
    end
  end

  describe "input shape" do
    test "input that isn't a list is invalid_input_format" do
      assert %{"success" => false, "errors" => [error]} =
               run(%{"action" => "create_posts", "input" => %{"title" => "One"}})

      assert error["type"] == "invalid_input_format"
      assert error["message"] == "Input parameter must be a list of maps"
      assert error["path"] == []
    end

    test "an entry that isn't a map is invalid_input_format at its index" do
      assert %{"success" => false, "errors" => [error]} =
               run(%{"action" => "create_posts", "input" => [%{"title" => "One"}, "Two"]})

      assert error["type"] == "invalid_input_format"
      assert error["message"] == "Input parameter must be a map"
      assert error["path"] == [1]
    end

    test "unknown keys are reported for every entry, each at its index" do
      assert %{"success" => false, "errors" => errors} =
               run(%{
                 "action" => "create_posts",
                 "input" => [%{"title" => "A", "titel" => "x"}, %{"bogus" => 1}]
               })

      assert for(e <- errors, do: {e["type"], e["fields"], e["path"]}) == [
               {"unknown_input", ["titel"], [0]},
               {"unknown_input", ["bogus"], [1]}
             ]
    end

    test "a nested unknown key's path starts with its entry's index" do
      assert %{"success" => false, "errors" => [error]} =
               run(%{
                 "action" => "create_posts",
                 "input" => [%{"title" => "A"}, %{"title" => "B", "stats" => %{"bogus" => 1}}]
               })

      assert error["type"] == "unknown_input"
      assert error["path"] == [1, "stats"]
    end

    test "the single create entrypoint still takes one map" do
      assert %{"success" => false, "errors" => [%{"type" => "invalid_input_format"} = error]} =
               run(%{"action" => "create_post", "input" => [%{"title" => "One"}]})

      assert error["message"] == "Input parameter must be a map"
    end
  end

  describe "validate_action" do
    test "valid inputs pass without creating anything" do
      title = "validated-#{System.unique_integer([:positive])}"

      assert %{"success" => true} =
               validate(%{"action" => "create_posts", "input" => [%{"title" => title}]})

      assert %{"success" => true, "data" => posts} =
               run(%{"action" => "list_posts", "fields" => ["title"]})

      refute title in titles(posts)
    end

    test "a bulk update checks each identity's record without changing it" do
      [a, b] = for _ <- 1..2, do: post!()
      bulk = %{"action" => "update_posts", "identity" => [a.id, b.id]}

      assert %{"success" => true} = validate(Map.put(bulk, "input", %{"viewCount" => 9}))
      assert Ash.get!(AshRpc.Test.Post, a.id).view_count == 0

      assert %{"success" => false, "errors" => errors} =
               validate(Map.put(bulk, "input", %{"title" => nil}))

      assert paths(errors) == [{"required", [0]}, {"required", [1]}]

      assert %{"success" => false, "errors" => errors} =
               validate(%{
                 "action" => "destroy_posts",
                 "identity" => [a.id, Ash.UUID.generate()]
               })

      assert paths(errors) == [{"not_found", [1]}]
    end

    test "each invalid input's errors carry its index" do
      assert %{"success" => false, "errors" => errors} =
               validate(%{
                 "action" => "create_posts",
                 "input" => [%{"viewCount" => 1}, %{"title" => "Fine"}, %{}]
               })

      assert for(e <- errors, do: {e["type"], e["fields"], e["path"]}) == [
               {"required", ["title"], [0]},
               {"required", ["title"], [2]}
             ]
    end
  end
end
