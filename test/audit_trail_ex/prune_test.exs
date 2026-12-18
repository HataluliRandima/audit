defmodule AuditTrailEx.PruneTest do
  use ExUnit.Case, async: false

  alias AuditTrailEx.Event
  alias AuditTrailEx.TestRepo, as: Repo
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo)
    :ok
  end

  defp insert_event!(days_ago, attrs \\ %{}) do
    inserted_at = DateTime.add(DateTime.utc_now(), -days_ago, :day)

    %Event{}
    |> Event.changeset(
      Map.merge(
        %{
          action: "update",
          schema: "MyApp.User",
          table: "users",
          record_id: "1",
          inserted_at: inserted_at
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  defp remaining_ages do
    Event
    |> Repo.all()
    |> Enum.map(&DateTime.diff(DateTime.utc_now(), &1.inserted_at, :day))
    |> Enum.sort()
  end

  test "deletes events older than the given age" do
    for days <- [1, 10, 100, 200], do: insert_event!(days)

    assert {:ok, 2} = AuditTrailEx.prune(Repo, older_than: {90, :day})
    assert remaining_ages() == [1, 10]
  end

  test "accepts weeks" do
    for days <- [1, 20], do: insert_event!(days)

    assert {:ok, 1} = AuditTrailEx.prune(Repo, older_than: {2, :week})
    assert remaining_ages() == [1]
  end

  test "deletes events inserted before a DateTime" do
    for days <- [1, 10, 100], do: insert_event!(days)

    cutoff = DateTime.add(DateTime.utc_now(), -5, :day)
    assert {:ok, 2} = AuditTrailEx.prune(Repo, before: cutoff)
    assert remaining_ages() == [1]
  end

  test "deletes in batches" do
    for _ <- 1..7, do: insert_event!(100)
    insert_event!(1)

    assert {:ok, 7} = AuditTrailEx.prune(Repo, older_than: {90, :day}, batch_size: 2)
    assert remaining_ages() == [1]
  end

  test "only deletes events matching the filters" do
    insert_event!(100, %{schema: "MyApp.Session"})
    insert_event!(100, %{schema: "MyApp.User", action: "delete"})
    insert_event!(100, %{schema: "MyApp.User"})

    assert {:ok, 1} = AuditTrailEx.prune(Repo, older_than: {90, :day}, schema: "MyApp.Session")
    assert {:ok, 1} = AuditTrailEx.prune(Repo, older_than: {90, :day}, action: :delete)
    assert [%Event{schema: "MyApp.User", action: "update"}] = Repo.all(Event)
  end

  test "requires :older_than or :before, and not both" do
    assert_raise ArgumentError, ~r/requires :older_than or :before/, fn ->
      AuditTrailEx.prune(Repo, schema: "MyApp.User")
    end

    assert_raise ArgumentError, ~r/not both/, fn ->
      AuditTrailEx.prune(Repo, older_than: {1, :day}, before: DateTime.utc_now())
    end
  end

  test "rejects invalid options" do
    assert_raise ArgumentError, ~r/:older_than must be/, fn ->
      AuditTrailEx.prune(Repo, older_than: {1, :month})
    end

    assert_raise ArgumentError, ~r/:older_than must be/, fn ->
      AuditTrailEx.prune(Repo, older_than: 90)
    end

    assert_raise ArgumentError, ~r/:older_than must be/, fn ->
      AuditTrailEx.prune(Repo, older_than: {"2", :week})
    end

    assert_raise ArgumentError, ~r/:before must be a DateTime/, fn ->
      AuditTrailEx.prune(Repo, before: ~D[2026-01-01])
    end

    assert_raise ArgumentError, ~r/:batch_size/, fn ->
      AuditTrailEx.prune(Repo, older_than: {1, :day}, batch_size: 0)
    end
  end

  test "emits a telemetry event" do
    test_pid = self()
    handler_id = "prune-test-#{System.unique_integer()}"

    :telemetry.attach(
      handler_id,
      [:audit_trail_ex, :events, :pruned],
      fn _name, measurements, metadata, _ ->
        send(test_pid, {:pruned, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    insert_event!(100)
    cutoff = DateTime.add(DateTime.utc_now(), -5, :day)
    {:ok, 1} = AuditTrailEx.prune(Repo, before: cutoff)

    assert_received {:pruned, %{count: 1, duration: duration}, %{cutoff: ^cutoff}}
    assert is_integer(duration)
  end
end
