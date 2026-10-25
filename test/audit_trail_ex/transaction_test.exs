defmodule AuditTrailEx.TransactionTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias AuditTrailEx.Event
  alias AuditTrailEx.Multi, as: AuditMulti
  alias AuditTrailEx.TestRepo, as: Repo
  alias AuditTrailEx.TestSchemas.Note
  alias AuditTrailEx.TestSchemas.User
  alias Ecto.Adapters.SQL.Sandbox

  describe "inside one transaction" do
    setup do
      :ok = Sandbox.checkout(Repo)
    end

    test "events record the database transaction id" do
      {:ok, _user, event} =
        AuditTrailEx.insert(Repo, User.changeset(%User{}, %{name: "A"}), return_audit: true)

      assert is_integer(event.transaction_id)
      assert Repo.reload!(event).transaction_id == event.transaction_id
    end

    test "events from AuditTrailEx and triggers share the transaction id" do
      {:ok, %{user_audit: user_event}} =
        Ecto.Multi.new()
        |> AuditMulti.insert(:user, User.changeset(%User{}, %{name: "A"}))
        |> Ecto.Multi.insert(:note, %Note{title: "N"})
        |> Repo.transaction()

      events = AuditTrailEx.by_transaction(Repo, user_event)

      assert events |> Enum.map(& &1.table) |> Enum.sort() == ["notes", "users"]
      assert Enum.all?(events, &(&1.transaction_id == user_event.transaction_id))
      assert AuditTrailEx.by_transaction(Repo, user_event.transaction_id) == events
    end

    test "by_transaction raises for events without a transaction id" do
      assert_raise ArgumentError, ~r/no transaction_id/, fn ->
        AuditTrailEx.by_transaction(Repo, %Event{transaction_id: nil})
      end
    end
  end

  describe "across transactions" do
    # Outside the SQL sandbox, so each transaction is real. Cleans up after itself.
    setup do
      :ok = Sandbox.checkout(Repo, sandbox: false)

      on_exit(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)
        Repo.delete_all(from e in Event, where: e.actor_id == "transaction-test")
        Repo.delete_all(from u in User, where: u.name == "transaction-test")
      end)
    end

    test "separate transactions get different ids" do
      opts = [actor: "transaction-test", return_audit: true]
      changeset = User.changeset(%User{}, %{name: "transaction-test"})

      {:ok, _, first} = AuditTrailEx.insert(Repo, changeset, opts)
      {:ok, _, second} = AuditTrailEx.insert(Repo, changeset, opts)

      assert first.transaction_id != second.transaction_id
      assert [%{id: id}] = AuditTrailEx.by_transaction(Repo, first)
      assert id == first.id
    end
  end
end
