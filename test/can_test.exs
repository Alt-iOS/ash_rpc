# SPDX-FileCopyrightText: 2025 ash_rpc contributors <https://github.com/ash-project/ash_rpc/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshRpc.CanTest do
  use ExUnit.Case, async: true

  alias AshRpc.Test.Ticket

  @profile AshRpc.Test.Profile
  @staff %{name: "ann", role: :staff}

  defp can(checks, actor \\ @staff),
    do: AshRpc.can_actions(@profile, %AshRpc.Context{actor: actor}, %{"checks" => checks})

  defp ticket!(owner),
    do:
      Ticket
      |> Ash.Changeset.for_create(:open, %{title: "T", owner: owner})
      |> Ash.create!(authorize?: false)

  defp paths(errors), do: for(e <- errors, do: {e["type"], e["path"]})

  test "answers each check from the action's policies, running none" do
    [mine, theirs] = [ticket!("ann"), ticket!("bob")]

    assert can(%{
             "list" => %{"action" => "list_tickets"},
             "open" => %{"action" => "open_ticket"},
             "close_mine" => %{"action" => "close_ticket", "identity" => mine.id},
             "close_theirs" => %{"action" => "close_ticket", "identity" => theirs.id},
             "escalate" => %{"action" => "escalate_ticket", "input" => %{"priority" => 3}},
             "escalate_urgent" => %{"action" => "escalate_ticket", "input" => %{"priority" => 9}},
             "purge" => %{"action" => "purge_ticket", "identity" => mine.id},
             "ping" => %{"action" => "ping_tickets"}
           }) == %{
             "success" => true,
             "data" => %{
               "list" => true,
               "open" => true,
               "close_mine" => true,
               "close_theirs" => false,
               "escalate" => true,
               "escalate_urgent" => false,
               "purge" => false,
               "ping" => true
             }
           }

    assert Ash.get!(Ticket, mine.id, authorize?: false).priority == 0
  end

  test "an update named by no record asks about the action, so a policy on the record doesn't refuse it, and runs none of its changes, which need a record" do
    assert %{"data" => %{"close" => true, "purge" => false}} =
             can(%{
               "close" => %{"action" => "close_ticket"},
               "purge" => %{"action" => "purge_ticket"}
             })
  end

  test "policies on the actor alone refuse a missing actor" do
    assert %{"data" => %{"list" => true, "open" => false, "ping" => false}} =
             can(
               %{
                 "list" => %{"action" => "list_tickets"},
                 "open" => %{"action" => "open_ticket"},
                 "ping" => %{"action" => "ping_tickets"}
               },
               nil
             )
  end

  test "an admin's checks differ from staff's by the same policies" do
    assert %{"data" => %{"escalate_urgent" => true}} =
             can(
               %{
                 "escalate_urgent" => %{
                   "action" => "escalate_ticket",
                   "input" => %{"priority" => 9}
                 }
               },
               %{name: "zed", role: :admin}
             )
  end

  test "a check on a record runs the queries its policies need; one on the action runs none" do
    replied = ticket!("ann")

    Ticket
    |> Ash.Changeset.for_create(:open, %{title: "Re", owner: "bob", parent_id: replied.id})
    |> Ash.create!(authorize?: false)

    assert %{"data" => %{"replied" => false, "quiet" => true, "any" => true}} =
             can(%{
               "replied" => %{"action" => "reopen_ticket", "identity" => replied.id},
               "quiet" => %{"action" => "reopen_ticket", "identity" => ticket!("ann").id},
               "any" => %{"action" => "reopen_ticket"}
             })
  end

  test "a record that is missing is a no" do
    assert %{"data" => %{"close" => false}} =
             can(%{"close" => %{"action" => "close_ticket", "identity" => Ash.UUID.generate()}})
  end

  test "a bulk check holds when it holds for every record or input" do
    [mine, also_mine, theirs] = [ticket!("ann"), ticket!("ann"), ticket!("bob")]

    assert %{"data" => %{"mine" => true, "mixed" => false, "open" => true, "none" => true}} =
             can(%{
               "mine" => %{"action" => "close_tickets", "identity" => [mine.id, also_mine.id]},
               "mixed" => %{"action" => "close_tickets", "identity" => [mine.id, theirs.id]},
               "open" => %{"action" => "open_tickets", "input" => [%{"priority" => 1}, %{}]},
               "none" => %{"action" => "open_tickets", "input" => []}
             })
  end

  test "checks on records read them in one query, however many checks name each" do
    [mine, theirs] = [ticket!("ann"), ticket!("bob")]
    me = self()
    id = "can-reads-#{inspect(make_ref())}"

    :telemetry.attach(
      id,
      [:ash, Ash.Domain.Info.short_name(AshRpc.Test.Domain), :read, :start],
      fn _event, _measure, meta, _config ->
        if self() == me, do: send(me, {:read, {meta.resource_short_name, meta.action}})
      end,
      nil
    )

    answer =
      can(%{
        "close_mine" => %{"action" => "close_ticket", "identity" => mine.id},
        "close_theirs" => %{"action" => "close_ticket", "identity" => theirs.id},
        "purge_mine" => %{"action" => "purge_ticket", "identity" => mine.id},
        "close_both" => %{"action" => "close_tickets", "identity" => [mine.id, theirs.id]},
        "close_gone" => %{"action" => "close_ticket", "identity" => Ash.UUID.generate()}
      })

    :telemetry.detach(id)

    assert answer["data"] == %{
             "close_mine" => true,
             "close_theirs" => false,
             "purge_mine" => false,
             "close_both" => false,
             "close_gone" => false
           }

    assert reads() == [ticket: :read]
  end

  test "a record read through an action that requires pagination is read alone" do
    comment =
      AshRpc.Test.Comment
      |> Ash.Changeset.for_create(:create, %{body: "Hi"})
      |> Ash.create!(authorize?: false)

    assert %{"data" => %{"edit" => true, "gone" => false}} =
             can(%{
               "edit" => %{"action" => "update_comment_page_required", "identity" => comment.id},
               "gone" => %{
                 "action" => "update_comment_page_required",
                 "identity" => Ash.UUID.generate()
               }
             })
  end

  defp reads do
    receive do
      {:read, resource} -> [resource | reads()]
    after
      0 -> []
    end
  end

  test "the tenant is the request's: a tenant param applies to every check, and a check names none" do
    note = Ash.create!(AshRpc.Test.Note, %{title: "N"}, tenant: "w1")
    check = %{"action" => "update_note", "identity" => note.id}

    answer = fn ctx, params ->
      AshRpc.can_actions(@profile, ctx, Map.merge(%{"checks" => %{"edit" => check}}, params))
    end

    assert %{"data" => %{"edit" => true}} = answer.(%AshRpc.Context{tenant: "w1"}, %{})
    assert %{"data" => %{"edit" => true}} = answer.(%AshRpc.Context{}, %{"tenant" => "w1"})

    assert %{"data" => %{"edit" => false}} =
             answer.(%AshRpc.Context{tenant: "w1"}, %{"tenant" => "w2"})

    for {ctx, named, held} <- [{"w1", "w2", true}, {"w2", "w1", false}] do
      assert %{"data" => %{"edit" => ^held}} =
               AshRpc.can_actions(@profile, %AshRpc.Context{tenant: ctx}, %{
                 "checks" => %{"edit" => Map.put(check, "tenant", named)}
               })
    end
  end

  test "a malformed check fails the request, its errors under its name" do
    assert %{"success" => false, "errors" => errors} =
             can(%{
               "fine" => %{"action" => "list_tickets"},
               "unknown" => %{"action" => "no_such_action"},
               "bad_identity" => %{"action" => "close_ticket", "identity" => %{"title" => "T"}}
             })

    assert Enum.sort(paths(errors)) == [
             {"action_not_found", ["unknown"]},
             {"invalid_identity", ["bad_identity", "identity"]}
           ]
  end

  test "checks that aren't a map of maps are invalid_checks" do
    for checks <- [nil, [], %{"x" => "list_tickets"}] do
      assert %{"success" => false, "errors" => [error]} = can(checks)
      assert {error["type"], error["path"]} == {"invalid_checks", ["checks"]}
    end
  end
end
