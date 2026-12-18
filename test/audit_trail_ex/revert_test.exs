defmodule AuditTrailEx.RevertTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias AuditTrailEx.Event
  alias AuditTrailEx.TestRepo, as: Repo
  alias AuditTrailEx.TestSchemas.Article
  alias AuditTrailEx.TestSchemas.Note
  alias AuditTrailEx.TestSchemas.ProjectMember
  alias AuditTrailEx.TestSchemas.User
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo)
    :ok
  end

  defp insert_user!(attrs) do
    {:ok, user, event} =
      AuditTrailEx.insert(Repo, User.changeset(%User{}, attrs), return_audit: true)

    {user, event}
  end

  defp update_user!(user, attrs) do
    {:ok, user, event} =
      AuditTrailEx.update(Repo, User.changeset(user, attrs), return_audit: true)

    {user, event}
  end

  describe "reverting an update" do
    test "sets the changed fields back and records the revert" do
      {user, _} = insert_user!(%{name: "Ana", role: "member"})
      {_user, event} = update_user!(user, %{name: "Anna", role: "admin"})

      assert {:ok, reverted, revert_event} =
               AuditTrailEx.revert(Repo, event,
                 actor: %{id: 7, type: "admin"},
                 metadata: %{reason: "mistake"},
                 return_audit: true
               )

      assert reverted.name == "Ana"
      assert reverted.role == "member"
      assert Repo.get!(User, user.id).name == "Ana"

      assert revert_event.action == "update"
      assert revert_event.actor_id == "7"
      assert revert_event.changes["name"] == %{"from" => "Anna", "to" => "Ana"}

      assert revert_event.metadata == %{
               "reason" => "mistake",
               "reverted_event_id" => event.id
             }
    end

    test "returns the record without the audit event by default" do
      {user, _} = insert_user!(%{name: "Ana"})
      {_user, event} = update_user!(user, %{name: "Anna"})

      assert {:ok, %User{name: "Ana"}} = AuditTrailEx.revert(Repo, event)
    end

    test "restores decimals, dates, arrays and maps" do
      {:ok, article} =
        AuditTrailEx.insert(
          Repo,
          Article.changeset(%Article{}, %{
            title: "T",
            price: Decimal.new("10.50"),
            published_at: ~N[2026-01-02 03:04:05],
            tags: ["a"],
            meta: %{"k" => 1}
          })
        )

      {:ok, _, event} =
        AuditTrailEx.update(
          Repo,
          Article.changeset(article, %{
            price: Decimal.new("12.00"),
            published_at: ~N[2026-02-03 04:05:06],
            tags: ["b", "c"],
            meta: %{"k" => 2}
          }),
          return_audit: true
        )

      assert {:ok, _} = AuditTrailEx.revert(Repo, event)

      reloaded = Repo.get!(Article, article.id)
      assert Decimal.equal?(reloaded.price, Decimal.new("10.50"))
      assert reloaded.published_at == ~N[2026-01-02 03:04:05]
      assert reloaded.tags == ["a"]
      assert reloaded.meta == %{"k" => 1}
    end

    test "returns a conflict when a field changed again since, and changes nothing" do
      {user, _} = insert_user!(%{name: "Ana", role: "member"})
      {user, event} = update_user!(user, %{name: "Anna", role: "admin"})
      {_user, _} = update_user!(user, %{name: "Annie"})

      assert {:error, {:conflict, [:name]}} = AuditTrailEx.revert(Repo, event)
      assert Repo.get!(User, user.id).name == "Annie"
      assert Repo.get!(User, user.id).role == "admin"
    end

    test "with force: true, overwrites fields that changed since" do
      {user, _} = insert_user!(%{name: "Ana"})
      {user, event} = update_user!(user, %{name: "Anna"})
      {_user, _} = update_user!(user, %{name: "Annie"})

      assert {:ok, %User{name: "Ana"}} = AuditTrailEx.revert(Repo, event, force: true)
    end

    test "redacted fields are not revertible" do
      {user, _} = insert_user!(%{name: "Ana", email: "a@example.com"})
      {_user, event} = update_user!(user, %{name: "Anna", email: "b@example.com"})

      assert {:error, {:not_revertible, [:email]}} = AuditTrailEx.revert(Repo, event)
      assert Repo.get!(User, user.id).name == "Anna"
    end

    test ":fields reverts only the given fields" do
      {user, _} = insert_user!(%{name: "Ana", email: "a@example.com", role: "member"})

      {_user, event} =
        update_user!(user, %{name: "Anna", email: "b@example.com", role: "admin"})

      assert {:ok, reverted} = AuditTrailEx.revert(Repo, event, fields: [:name])
      assert reverted.name == "Ana"
      assert reverted.email == "b@example.com"
      assert reverted.role == "admin"
    end

    test ":fields raises for fields the event did not change" do
      {user, _} = insert_user!(%{name: "Ana"})
      {_user, event} = update_user!(user, %{name: "Anna"})

      assert_raise ArgumentError, ~r/not changed by this event/, fn ->
        AuditTrailEx.revert(Repo, event, fields: [:role])
      end
    end

    test "fields Ecto sets on update are left for Ecto to set" do
      before = ~U[2020-01-01 00:00:00Z]
      user = Repo.insert!(%User{name: "Ana", inserted_at: before, updated_at: before})

      event = %Event{
        id: Ecto.UUID.generate(),
        action: "update",
        schema: inspect(User),
        record_id: to_string(user.id),
        changes: %{
          "name" => %{"from" => "Old", "to" => "Ana"},
          "updated_at" => %{"from" => "2019-01-01T00:00:00Z", "to" => "2020-01-01T00:00:00Z"}
        }
      }

      assert {:ok, reverted} = AuditTrailEx.revert(Repo, event)
      assert reverted.name == "Old"
      assert DateTime.compare(reverted.updated_at, before) == :gt
    end

    test "returns :not_found when the record no longer exists" do
      {user, _} = insert_user!(%{name: "Ana"})
      {user, event} = update_user!(user, %{name: "Anna"})
      Repo.delete!(user)

      assert {:error, :not_found} = AuditTrailEx.revert(Repo, event)
    end

    test "works with composite primary keys" do
      {:ok, member} =
        AuditTrailEx.insert(
          Repo,
          ProjectMember.changeset(%ProjectMember{}, %{project_id: 1, user_id: 2})
        )

      {:ok, _, event} =
        AuditTrailEx.update(Repo, ProjectMember.changeset(member, %{role: "owner"}),
          return_audit: true
        )

      assert {:ok, %ProjectMember{role: "developer"}} = AuditTrailEx.revert(Repo, event)
      assert Repo.get_by!(ProjectMember, project_id: 1, user_id: 2).role == "developer"
    end
  end

  describe "reverting an insert" do
    test "deletes the record" do
      {user, event} = insert_user!(%{name: "Ana"})

      assert {:ok, _deleted, revert_event} =
               AuditTrailEx.revert(Repo, event, return_audit: true)

      assert Repo.get(User, user.id) == nil
      assert revert_event.action == "delete"
      assert revert_event.metadata["reverted_event_id"] == event.id
    end

    test "returns a conflict when the record changed since" do
      {user, event} = insert_user!(%{name: "Ana"})
      update_user!(user, %{name: "Anna"})

      assert {:error, {:conflict, [:name]}} = AuditTrailEx.revert(Repo, event)
      assert Repo.get(User, user.id)
    end

    test "ignores redacted fields when checking for conflicts" do
      {user, event} = insert_user!(%{name: "Ana", email: "a@example.com"})

      assert {:ok, _} = AuditTrailEx.revert(Repo, event)
      assert Repo.get(User, user.id) == nil
    end

    test "rejects the :fields option" do
      {_user, event} = insert_user!(%{name: "Ana"})

      assert_raise ArgumentError, ~r/only applies to update events/, fn ->
        AuditTrailEx.revert(Repo, event, fields: [:name])
      end
    end
  end

  describe "reverting a delete" do
    test "inserts the record again with its previous values and primary key" do
      {:ok, article} =
        AuditTrailEx.insert(
          Repo,
          Article.changeset(%Article{}, %{
            title: "T",
            price: Decimal.new("10.50"),
            published_at: ~N[2026-01-02 03:04:05],
            tags: ["a"],
            meta: %{"k" => 1},
            status: "published"
          })
        )

      {:ok, _, event} = AuditTrailEx.delete(Repo, article, return_audit: true)

      assert {:ok, restored, revert_event} =
               AuditTrailEx.revert(Repo, event, return_audit: true)

      assert revert_event.action == "insert"
      assert restored.id == article.id

      reloaded = Repo.get!(Article, article.id)
      assert reloaded.title == "T"
      assert reloaded.status == "published"
      assert Decimal.equal?(reloaded.price, Decimal.new("10.50"))
      assert reloaded.published_at == ~N[2026-01-02 03:04:05]
      assert reloaded.tags == ["a"]
      assert reloaded.meta == %{"k" => 1}
      assert reloaded.inserted_at == article.inserted_at
    end

    test "restores nil values, and gives excluded fields their default" do
      {user, _} = insert_user!(%{name: "Ana", role: nil, password_hash: "h", api_token: "t"})
      assert user.role == nil

      {:ok, _, event} = AuditTrailEx.delete(Repo, user, return_audit: true)
      assert {:ok, _} = AuditTrailEx.revert(Repo, event)

      reloaded = Repo.get!(User, user.id)
      assert reloaded.name == "Ana"
      # The schema default is "member": nil must not become the default.
      assert reloaded.role == nil
      # Excluded fields were never recorded.
      assert reloaded.password_hash == nil
      assert reloaded.api_token == nil
    end

    test "redacted fields are not revertible" do
      {user, _} = insert_user!(%{name: "Ana", email: "a@example.com"})
      {:ok, _, event} = AuditTrailEx.delete(Repo, user, return_audit: true)

      assert {:error, {:not_revertible, [:email]}} = AuditTrailEx.revert(Repo, event)
      assert Repo.get(User, user.id) == nil
    end

    test "returns :already_exists when the record exists again" do
      {user, _} = insert_user!(%{name: "Ana"})
      {:ok, _, event} = AuditTrailEx.delete(Repo, user, return_audit: true)
      assert {:ok, _} = AuditTrailEx.revert(Repo, event)

      assert {:error, :already_exists} = AuditTrailEx.revert(Repo, event)
    end
  end

  describe "events recorded by triggers" do
    test "are reverted, including columns with a different field name" do
      note = Repo.insert!(%Note{title: "A", rating: 1})
      Repo.update_all(where(Note, id: ^note.id), set: [title: "B", rating: 2])

      [event] =
        Repo.all(from e in Event, where: e.table == "notes" and e.action == "update")

      assert event.changes["score"] == %{"from" => 1, "to" => 2}

      assert {:ok, reverted} = AuditTrailEx.revert(Repo, event)
      assert reverted.title == "A"
      assert reverted.rating == 1
      assert Repo.get!(Note, note.id).rating == 1
    end

    test "columns the schema does not have are not revertible" do
      note = Repo.insert!(%Note{title: "A"})

      event = %Event{
        id: Ecto.UUID.generate(),
        action: "update",
        schema: inspect(Note),
        record_id: to_string(note.id),
        changes: %{
          "title" => %{"from" => "Z", "to" => "A"},
          "removed" => %{"from" => 1, "to" => 2}
        }
      }

      assert {:error, {:not_revertible, ["removed"]}} = AuditTrailEx.revert(Repo, event)
    end
  end

  test "returns :unknown_schema for events of modules that are not Ecto schemas" do
    for schema <- ["Nope.Missing", "AuditTrailEx.TestSchemas.Address", "not a module"] do
      event = %Event{action: "update", schema: schema, record_id: "1", changes: %{}}
      assert {:error, :unknown_schema} = AuditTrailEx.revert(Repo, event)
    end
  end
end
