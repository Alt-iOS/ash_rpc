# SPDX-FileCopyrightText: 2025 ash_rpc contributors <https://github.com/ash-project/ash_rpc/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshRpc.Test.Ticket.Urgent do
  @moduledoc false
  # The changeset sets a priority above 5.
  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "sets an urgent priority"

  @impl true
  def match?(_actor, %{subject: %Ash.Changeset{} = changeset}, _opts),
    do: (Ash.Changeset.get_attribute(changeset, :priority) || 0) > 5

  def match?(_actor, _context, _opts), do: false
end

defmodule AshRpc.Test.Ticket do
  @moduledoc false
  # Policies for `can_actions`: anyone reads, an actor opens, an owner closes
  # their own (a filter on the record), staff escalates but not to urgent (a
  # check on the input) where an admin may, nobody purges, an actor pings,
  # and a ticket reopens unless it has replies (a filter on a relationship).
  use Ash.Resource,
    domain: AshRpc.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  ets do
    private? true
  end

  attributes do
    uuid_primary_key :id, public?: true
    attribute :title, :string, allow_nil?: false, public?: true
    attribute :owner, :string, public?: true
    attribute :priority, :integer, default: 0, public?: true
  end

  relationships do
    belongs_to :parent, __MODULE__, public?: true
    has_many :replies, __MODULE__, destination_attribute: :parent_id, public?: true
  end

  actions do
    defaults [:read]

    create :open do
      accept [:title, :owner, :priority, :parent_id]
    end

    update :reopen do
      accept []
    end

    update :close do
      accept []

      change fn changeset, _context ->
        Ash.Changeset.change_attribute(changeset, :title, String.trim(changeset.data.title))
      end
    end

    update :escalate do
      accept [:priority]
    end

    destroy :purge

    action :ping, :string do
      run fn _input, _context -> {:ok, "pong"} end
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if always()
    end

    policy action([:open, :ping]) do
      authorize_if actor_present()
    end

    policy action(:close) do
      authorize_if expr(owner == ^actor(:name))
    end

    policy action(:escalate) do
      authorize_if actor_attribute_equals(:role, :admin)
      forbid_if AshRpc.Test.Ticket.Urgent
      authorize_if actor_attribute_equals(:role, :staff)
    end

    policy action(:purge) do
      forbid_if always()
    end

    policy action(:reopen) do
      forbid_if expr(exists(replies, true))
      authorize_if always()
    end
  end
end
