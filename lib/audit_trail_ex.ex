defmodule AuditTrailEx do
  @moduledoc """
  A transaction-safe audit logging and change-history library for Elixir and Ecto.

  AuditTrailEx provides:
    * **Atomic Transaction Safety**: Mutations and audit events are executed in the same database transaction.
    * **Field-level Diffing**: Automatically tracks changed fields with `:from` and `:to` values.
    * **Sensitive Data Protection**: Global, schema-level, and per-call field exclusions and redactions.
    * **Flexible Actor Identification**: Protocol-based actor resolution supporting users, admins, API keys, or automated system jobs.
    * **Composable History Queries**: Query builders for filtering by record, actor, action, and date range.
    * **Human-Readable Output**: Helpers for displaying audit diffs in web UIs, notifications, and logs.
    * **First-Class Ecto.Multi Support**: Native pipeline integration.
    * **Telemetry Support**: Rich metrics and lifecycle events without sensitive data leaks.
    * **Reverting Changes**: Undo the change recorded by an event with `revert/3`.
    * **Retention**: Delete old events with `prune/2`.

  ## Quickstart

  ### Basic Mutation

      # Insert
      {:ok, user} = AuditTrailEx.insert(Repo, User.changeset(%User{}, params), actor: current_user)

      # Update
      {:ok, updated_user} = AuditTrailEx.update(Repo, User.changeset(user, new_params), actor: current_user)

      # Delete
      {:ok, deleted_user} = AuditTrailEx.delete(Repo, user, actor: current_user)

  ### Ecto.Multi Pipeline

      Ecto.Multi.new()
      |> AuditTrailEx.Multi.update(:user, user_changeset, actor: current_user)
      |> Repo.transaction()

  ### Querying Audit History

      # Get all audit events for a record
      events = AuditTrailEx.history(Repo, User, user.id)

      # Describe changes in human-readable terms
      AuditTrailEx.describe(List.first(events))
  """

  import Ecto.Query, only: [from: 2]

  alias AuditTrailEx.Event
  alias AuditTrailEx.Formatter
  alias AuditTrailEx.Multi, as: AuditMulti
  alias AuditTrailEx.Query, as: AuditQuery
  alias AuditTrailEx.Revert
  alias AuditTrailEx.Telemetry
  alias AuditTrailEx.Trigger

  @doc """
  Inserts a struct or changeset and logs an audit event within a transaction.

  The event records every non-nil persisted field of the inserted row, including values
  set by Ecto or the database such as the primary key, timestamps and defaults.

  When called with `Ecto.Multi`, delegates to `AuditTrailEx.Multi.insert/4`.

  ## Options

    * `:actor` - user struct, map, or identifier performing the operation
    * `:actor_id` - explicit string actor ID
    * `:actor_type` - explicit string actor type
    * `:metadata` - map of arbitrary contextual metadata
    * `:excluded_fields` - fields to exclude from logging
    * `:redacted_fields` - fields to mask with `[REDACTED]`
    * `:return_audit` - boolean, when `true` returns `{:ok, record, audit_event}` (default: `false`)

  ## Examples

      {:ok, user} = AuditTrailEx.insert(Repo, User.changeset(%User{}, attrs), actor: current_user)
  """
  @spec insert(
          module() | Ecto.Multi.t(),
          Ecto.Changeset.t() | struct() | Ecto.Multi.name(),
          keyword() | Ecto.Changeset.t() | struct()
        ) ::
          {:ok, struct()} | {:ok, struct(), Event.t() | nil} | {:error, term()} | Ecto.Multi.t()
  def insert(repo, changeset_or_struct) do
    insert(repo, changeset_or_struct, [])
  end

  def insert(%Ecto.Multi{} = multi, name, changeset_or_struct) do
    AuditMulti.insert(multi, name, changeset_or_struct, [])
  end

  def insert(repo, changeset_or_struct, opts) when is_list(opts) do
    multi =
      Ecto.Multi.new()
      |> AuditMulti.insert(:record, changeset_or_struct, opts)

    case repo.transaction(multi) do
      {:ok, %{record: record, record_audit: audit}} ->
        if Keyword.get(opts, :return_audit, false) do
          {:ok, record, audit}
        else
          {:ok, record}
        end

      {:error, _step, error_val, _} ->
        {:error, error_val}

      {:error, other} ->
        {:error, other}
    end
  end

  @doc """
  Inserts a struct or changeset with an `Ecto.Multi`.
  """
  @spec insert(Ecto.Multi.t(), Ecto.Multi.name(), Ecto.Changeset.t() | struct(), keyword()) ::
          Ecto.Multi.t()
  def insert(%Ecto.Multi{} = multi, name, changeset_or_struct, opts) do
    AuditMulti.insert(multi, name, changeset_or_struct, opts)
  end

  @doc """
  Updates a changeset and logs an audit event within a transaction.

  When called with `Ecto.Multi`, delegates to `AuditTrailEx.Multi.update/4`.

  ## Options

    * `:actor` - user struct, map, or identifier performing the operation
    * `:actor_id` - explicit string actor ID
    * `:actor_type` - explicit string actor type
    * `:metadata` - map of arbitrary contextual metadata
    * `:excluded_fields` - fields to exclude from logging
    * `:redacted_fields` - fields to mask with `[REDACTED]`
    * `:ignore_empty` - when `true`, skips creating audit log if no fields changed
    * `:return_audit` - boolean, when `true` returns `{:ok, record, audit_event}` (default: `false`)

  ## Examples

      {:ok, user} = AuditTrailEx.update(Repo, User.changeset(user, attrs), actor: current_user)
  """
  @spec update(
          module() | Ecto.Multi.t(),
          Ecto.Changeset.t() | Ecto.Multi.name(),
          keyword() | Ecto.Changeset.t()
        ) ::
          {:ok, struct()} | {:ok, struct(), Event.t() | nil} | {:error, term()} | Ecto.Multi.t()
  def update(repo, %Ecto.Changeset{} = changeset) do
    update(repo, changeset, [])
  end

  def update(%Ecto.Multi{} = multi, name, %Ecto.Changeset{} = changeset) do
    AuditMulti.update(multi, name, changeset, [])
  end

  def update(repo, %Ecto.Changeset{} = changeset, opts) when is_list(opts) do
    multi =
      Ecto.Multi.new()
      |> AuditMulti.update(:record, changeset, opts)

    case repo.transaction(multi) do
      {:ok, %{record: record, record_audit: audit}} ->
        if Keyword.get(opts, :return_audit, false) do
          {:ok, record, audit}
        else
          {:ok, record}
        end

      {:error, _step, error_val, _} ->
        {:error, error_val}

      {:error, other} ->
        {:error, other}
    end
  end

  @doc """
  Updates a changeset with an `Ecto.Multi`.
  """
  @spec update(Ecto.Multi.t(), Ecto.Multi.name(), Ecto.Changeset.t(), keyword()) ::
          Ecto.Multi.t()
  def update(%Ecto.Multi{} = multi, name, %Ecto.Changeset{} = changeset, opts) do
    AuditMulti.update(multi, name, changeset, opts)
  end

  @doc """
  Deletes a struct or changeset and logs an audit event within a transaction.

  When called with `Ecto.Multi`, delegates to `AuditTrailEx.Multi.delete/4`.

  ## Options

    * `:actor` - user struct, map, or identifier performing the operation
    * `:actor_id` - explicit string actor ID
    * `:actor_type` - explicit string actor type
    * `:metadata` - map of arbitrary contextual metadata
    * `:excluded_fields` - fields to exclude from logging
    * `:redacted_fields` - fields to mask with `[REDACTED]`
    * `:return_audit` - boolean, when `true` returns `{:ok, record, audit_event}` (default: `false`)

  ## Examples

      {:ok, user} = AuditTrailEx.delete(Repo, user, actor: current_user)
  """
  @spec delete(
          module() | Ecto.Multi.t(),
          Ecto.Changeset.t() | struct() | Ecto.Multi.name(),
          keyword() | Ecto.Changeset.t() | struct()
        ) ::
          {:ok, struct()} | {:ok, struct(), Event.t() | nil} | {:error, term()} | Ecto.Multi.t()
  def delete(repo, struct_or_changeset) do
    delete(repo, struct_or_changeset, [])
  end

  def delete(%Ecto.Multi{} = multi, name, struct_or_changeset) do
    AuditMulti.delete(multi, name, struct_or_changeset, [])
  end

  def delete(repo, struct_or_changeset, opts) when is_list(opts) do
    multi =
      Ecto.Multi.new()
      |> AuditMulti.delete(:record, struct_or_changeset, opts)

    case repo.transaction(multi) do
      {:ok, %{record: record, record_audit: audit}} ->
        if Keyword.get(opts, :return_audit, false) do
          {:ok, record, audit}
        else
          {:ok, record}
        end

      {:error, _step, error_val, _} ->
        {:error, error_val}

      {:error, other} ->
        {:error, other}
    end
  end

  @doc """
  Deletes a struct or changeset with an `Ecto.Multi`.
  """
  @spec delete(Ecto.Multi.t(), Ecto.Multi.name(), Ecto.Changeset.t() | struct(), keyword()) ::
          Ecto.Multi.t()
  def delete(%Ecto.Multi{} = multi, name, struct_or_changeset, opts) do
    AuditMulti.delete(multi, name, struct_or_changeset, opts)
  end

  @doc """
  General auditing helper that infers the action or delegates to `insert`, `update`, or `delete`.

  Can accept an `Ecto.Changeset` or struct.
  """
  @spec audit(module(), Ecto.Changeset.t() | struct(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), Event.t() | nil} | {:error, term()}
  def audit(repo, changeset_or_struct, opts \\ [])

  def audit(repo, %Ecto.Changeset{action: :delete} = cs, opts), do: delete(repo, cs, opts)
  def audit(repo, %Ecto.Changeset{action: :update} = cs, opts), do: update(repo, cs, opts)
  def audit(repo, %Ecto.Changeset{action: :insert} = cs, opts), do: insert(repo, cs, opts)

  def audit(repo, %Ecto.Changeset{} = cs, opts) do
    case Keyword.get(opts, :action) do
      :delete ->
        delete(repo, cs, opts)

      :update ->
        update(repo, cs, opts)

      :insert ->
        insert(repo, cs, opts)

      _ ->
        if cs.data && primary_key_present?(cs.data) do
          update(repo, cs, opts)
        else
          insert(repo, cs, opts)
        end
    end
  end

  def audit(repo, struct, opts) when is_struct(struct) do
    case Keyword.get(opts, :action, :insert) do
      :delete ->
        delete(repo, struct, opts)

      :insert ->
        insert(repo, struct, opts)

      :update ->
        raise ArgumentError, "AuditTrailEx.audit/3 requires an Ecto.Changeset for updates"
    end
  end

  @doc """
  Runs `fun` in a transaction with the actor and metadata recorded by audit triggers.

  Only affects events recorded by `AuditTrailEx.Trigger`. Returns the result of
  `repo.transaction/1`. Accepts the same `:actor`, `:actor_id`, `:actor_type` and
  `:metadata` options as `update/3`.

  ## Examples

      {:ok, {count, nil}} =
        AuditTrailEx.with_context(Repo, [actor: current_user], fn ->
          Repo.update_all(User, set: [role: "member"])
        end)
  """
  @spec with_context(module(), keyword(), (-> result)) :: {:ok, result} | {:error, term()}
        when result: term()
  def with_context(repo, opts, fun) do
    repo.transaction(fn ->
      Trigger.put_context(repo, opts)
      fun.()
    end)
  end

  @doc """
  Sets the actor and metadata recorded by audit triggers for the rest of the current
  transaction. See `AuditTrailEx.Trigger.put_context/2`.
  """
  @spec put_context(module(), keyword()) :: :ok
  defdelegate put_context(repo, opts), to: Trigger

  @doc """
  Retrieves audit history for a given schema and record ID.

  ## Examples

      events = AuditTrailEx.history(Repo, User, user.id)
      events = AuditTrailEx.history(Repo, User, user.id, action: :update, limit: 10)
  """
  @spec history(module(), module() | String.t(), term(), keyword()) :: [Event.t()]
  def history(repo, schema, record_id, opts \\ []) do
    AuditQuery.base()
    |> AuditQuery.for_record(schema, record_id)
    |> AuditQuery.filter(opts)
    |> repo.all()
  end

  @doc """
  Retrieves audit events associated with a specific actor ID.
  """
  @spec by_actor(module(), term(), keyword()) :: [Event.t()]
  def by_actor(repo, actor_id, opts \\ []) do
    actor_type = Keyword.get(opts, :actor_type)

    AuditQuery.base()
    |> AuditQuery.by_actor(actor_id, actor_type)
    |> AuditQuery.filter(opts)
    |> repo.all()
  end

  @doc """
  Retrieves audit events by action (`:insert`, `:update`, or `:delete`).
  """
  @spec by_action(module(), atom() | String.t(), keyword()) :: [Event.t()]
  def by_action(repo, action, opts \\ []) do
    AuditQuery.base()
    |> AuditQuery.by_action(action)
    |> AuditQuery.filter(opts)
    |> repo.all()
  end

  @doc """
  Retrieves the audit events written in one database transaction (PostgreSQL only).

  Accepts a transaction id or an `AuditTrailEx.Event`, to find every change committed
  together with it, across all tables, including changes recorded by
  `AuditTrailEx.Trigger`.

  ## Examples

      [event | _] = AuditTrailEx.history(Repo, User, user.id)
      AuditTrailEx.by_transaction(Repo, event)
  """
  @spec by_transaction(module(), integer() | Event.t(), keyword()) :: [Event.t()]
  def by_transaction(repo, transaction_id_or_event, opts \\ []) do
    AuditQuery.base()
    |> AuditQuery.by_transaction(transaction_id_or_event)
    |> AuditQuery.filter(opts)
    |> repo.all()
  end

  @doc """
  Undoes the change recorded by an audit event, and records the revert as a new event.

    * Reverting an `update` sets the fields it changed back to their previous values.
    * Reverting an `insert` deletes the record.
    * Reverting a `delete` inserts the record again, with the values it had when it was
      deleted.

  The revert is written with `update/3`, `delete/3` or `insert/3`, so it is audited like
  any other change. Its event has `"reverted_event_id"` in its metadata, along with any
  `:metadata` you pass. Works with events recorded by AuditTrailEx and by
  `AuditTrailEx.Trigger`.

  ## Conflicts

  If a field has been changed again since the event, reverting would overwrite the newer
  value, so `revert/3` returns `{:error, {:conflict, fields}}` and changes nothing. Pass
  `force: true` to revert anyway. Only fields recorded in the event are checked.

  ## What cannot be restored

    * Redacted fields were stored as `"[REDACTED]"`, so their values cannot be restored:
      reverting an update or delete that recorded one returns
      `{:error, {:not_revertible, fields}}`. Revert the other fields of an update with
      the `:fields` option.
    * Excluded fields are not recorded. Reverting an update leaves them as they are, and
      reverting a delete gives them the schema's default value.
    * Values recorded for a column the schema no longer has, or that no longer fit the
      field's type, are also `:not_revertible`.
    * Fields that Ecto sets on every update, such as `updated_at`, are not reverted:
      Ecto sets them to the time of the revert.

  ## Options

  Accepts the options of `update/3`, such as `:actor` and `:metadata`, for the revert's
  own event, and:

    * `:fields` - for update events, revert only these fields (a list of atoms)
    * `:force` - when `true`, revert even if a field has changed since the event
      (default: `false`)
    * `:return_audit` - when `true`, returns `{:ok, record, audit_event}`
      (default: `false`)

  ## Return values

    * `{:ok, record}` - the record as it is after the revert (for an insert event, the
      deleted record)
    * `{:error, {:conflict, fields}}` - these fields have changed since the event
    * `{:error, {:not_revertible, fields}}` - these fields cannot be restored
    * `{:error, :not_found}` - the record of an update or insert event no longer exists
    * `{:error, :already_exists}` - the record of a delete event exists again
    * `{:error, :unknown_schema}` - the event's schema is not an Ecto schema in this
      application
    * `{:error, %Ecto.Changeset{}}` - writing the record failed

  ## Examples

      [event | _] = AuditTrailEx.history(Repo, User, user.id, action: :update)
      {:ok, user} = AuditTrailEx.revert(Repo, event, actor: current_user)

      # Only some fields
      {:ok, user} = AuditTrailEx.revert(Repo, event, fields: [:name], actor: current_user)
  """
  @spec revert(module(), Event.t(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), Event.t()} | {:error, term()}
  def revert(repo, %Event{} = event, opts \\ []), do: Revert.revert(repo, event, opts)

  @doc """
  Deletes audit events older than a cutoff, and returns how many were deleted.

  Requires `:older_than` or `:before`, so that it never deletes every event by mistake.
  Events are deleted in batches, each in its own statement, so that a large prune does
  not hold locks for long. Run it from a scheduled job, e.g. a daily Oban cron job.

  ## Options

    * `:older_than` - an age, `{amount, unit}` where unit is `:week`, `:day`, `:hour`,
      `:minute` or `:second`, e.g. `{90, :day}`
    * `:before` - a `DateTime`: delete events inserted before it
    * `:schema`, `:action`, `:actor_id`, `:actor_type` - only delete matching events
    * `:batch_size` - events deleted per statement (default: `10_000`)

  Emits a `[:audit_trail_ex, :events, :pruned]` telemetry event.

  ## Examples

      {:ok, count} = AuditTrailEx.prune(Repo, older_than: {90, :day})
      {:ok, count} = AuditTrailEx.prune(Repo, older_than: {30, :day}, schema: MyApp.Session)
  """
  @spec prune(module(), keyword()) :: {:ok, non_neg_integer()}
  def prune(repo, opts) do
    cutoff = prune_cutoff!(opts)
    batch_size = Keyword.get(opts, :batch_size, 10_000)

    unless is_integer(batch_size) and batch_size > 0 do
      raise ArgumentError, ":batch_size must be a positive integer, got: #{inspect(batch_size)}"
    end

    query =
      from(e in Event, where: e.inserted_at < ^cutoff)
      |> AuditQuery.filter(Keyword.take(opts, [:schema, :action, :actor_id, :actor_type]))

    start_time = System.monotonic_time()
    count = prune_batches(repo, query, batch_size, 0)
    Telemetry.events_pruned(count, cutoff, System.monotonic_time() - start_time)

    {:ok, count}
  end

  @prune_units [:week, :day, :hour, :minute, :second]

  defp prune_cutoff!(opts) do
    case {Keyword.fetch(opts, :older_than), Keyword.fetch(opts, :before)} do
      {{:ok, older_than}, :error} ->
        older_than_cutoff!(older_than)

      {:error, {:ok, %DateTime{} = before}} ->
        before

      {:error, {:ok, other}} ->
        raise ArgumentError, ":before must be a DateTime, got: #{inspect(other)}"

      {:error, :error} ->
        raise ArgumentError, "AuditTrailEx.prune/2 requires :older_than or :before"

      {{:ok, _}, {:ok, _}} ->
        raise ArgumentError, "AuditTrailEx.prune/2 accepts :older_than or :before, not both"
    end
  end

  defp older_than_cutoff!({weeks, :week}) when is_integer(weeks),
    do: older_than_cutoff!({weeks * 7, :day})

  defp older_than_cutoff!({amount, unit})
       when is_integer(amount) and amount >= 0 and unit in @prune_units do
    DateTime.add(DateTime.utc_now(), -amount, unit)
  end

  defp older_than_cutoff!(other) do
    raise ArgumentError,
          ":older_than must be {amount, unit} with unit one of " <>
            "#{inspect(@prune_units)}, got: #{inspect(other)}"
  end

  defp prune_batches(repo, query, batch_size, total) do
    ids = from(e in query, select: e.id, limit: ^batch_size)
    {deleted, _} = repo.delete_all(from(e in Event, where: e.id in subquery(ids)))
    total = total + deleted

    if deleted < batch_size do
      total
    else
      prune_batches(repo, query, batch_size, total)
    end
  end

  @doc """
  Describes field changes in a structured format (`AuditTrailEx.ChangeDescription`).
  """
  @spec describe(Event.t() | map()) :: [AuditTrailEx.ChangeDescription.t()]
  def describe(event_or_changes), do: Formatter.describe(event_or_changes)

  @doc """
  Formats field changes into human-readable text.
  """
  @spec describe_text(Event.t() | map() | [AuditTrailEx.ChangeDescription.t()]) :: String.t()
  def describe_text(event_or_changes), do: Formatter.to_text(event_or_changes)

  defp primary_key_present?(%{__struct__: schema} = data) do
    if function_exported?(schema, :__schema__, 1) do
      pks = schema.__schema__(:primary_key)
      Enum.all?(pks, fn pk -> not is_nil(Map.get(data, pk)) end)
    else
      not is_nil(Map.get(data, :id))
    end
  end

  defp primary_key_present?(_), do: false
end
