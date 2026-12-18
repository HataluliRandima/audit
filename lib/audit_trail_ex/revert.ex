defmodule AuditTrailEx.Revert do
  @moduledoc false
  # Implements `AuditTrailEx.revert/3`.

  import Ecto.Query

  alias AuditTrailEx.Event
  alias AuditTrailEx.Filter
  alias AuditTrailEx.Serializer

  @default_redaction_text "[REDACTED]"
  @module_name ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/

  @spec revert(module(), Event.t(), keyword()) ::
          {:ok, struct()} | {:ok, struct(), Event.t()} | {:error, term()}
  def revert(repo, %Event{} = event, opts) do
    with {:ok, schema} <- schema_module(event.schema) do
      audit_opts = audit_opts(event, opts)

      result = repo.transaction(fn -> run!(repo, schema, event, opts, audit_opts) end)

      reply(result, Keyword.get(opts, :return_audit, false))
    end
  end

  # Runs inside the transaction, and rolls it back on error.
  defp run!(repo, schema, event, opts, audit_opts) do
    case run(repo, schema, event, opts, audit_opts) do
      {:ok, record, audit} -> {record, audit}
      {:error, reason} -> repo.rollback(reason)
    end
  end

  defp reply({:ok, {record, audit}}, true = _return_audit), do: {:ok, record, audit}
  defp reply({:ok, {record, _audit}}, false = _return_audit), do: {:ok, record}
  defp reply({:error, reason}, _return_audit), do: {:error, reason}

  # An update is reverted by setting the changed fields back to their previous values.
  defp run(repo, schema, %Event{action: "update"} = event, opts, audit_opts) do
    {known, unknown} = normalize(schema, event.changes)
    {diffs, unknown} = select_fields(schema, known, unknown, Keyword.get(opts, :fields))

    with :ok <- check_revertible(schema, diffs, unknown, "from", opts),
         {:ok, record} <- fetch(repo, schema, event),
         :ok <- check_conflicts(schema, record, diffs, opts) do
      changeset = Ecto.Changeset.change(record, load(schema, diffs, "from"))
      AuditTrailEx.update(repo, changeset, audit_opts)
    end
  end

  # An insert is reverted by deleting the record.
  defp run(repo, schema, %Event{action: "insert"} = event, opts, audit_opts) do
    reject_fields_option!(opts, :insert)
    {known, _unknown} = normalize(schema, event.changes)

    # Only fields whose recorded value can be compared are checked for conflicts.
    comparable =
      known
      |> Map.drop(autoupdate_fields(schema))
      |> Map.reject(fn {field, diff} ->
        redacted?(diff, opts) or match?({:error, _}, load_field(schema, field, diff["to"]))
      end)

    with {:ok, record} <- fetch(repo, schema, event),
         :ok <- check_conflicts(schema, record, comparable, opts) do
      AuditTrailEx.delete(repo, record, audit_opts)
    end
  end

  # A delete is reverted by inserting the record again with its previous values.
  defp run(repo, schema, %Event{action: "delete"} = event, opts, audit_opts) do
    reject_fields_option!(opts, :delete)
    {known, unknown} = normalize(schema, event.changes)

    with :ok <- check_revertible(schema, known, unknown, "from", opts),
         :ok <- check_absent(repo, schema, event) do
      changeset =
        schema.__struct__()
        |> Ecto.Changeset.change(restored_attrs(schema, load(schema, known, "from"), opts))
        |> Ecto.Changeset.unique_constraint(schema.__schema__(:primary_key),
          name: "#{schema.__schema__(:source)}_pkey"
        )

      AuditTrailEx.insert(repo, changeset, audit_opts)
    end
  end

  # AuditTrailEx does not record nil values, so a field missing from the event was nil,
  # unless it is excluded from auditing: those keep the schema default.
  defp restored_attrs(schema, values, opts) do
    empty = schema.__struct__()

    Map.new(schema.__schema__(:fields), fn field ->
      {field, restored_value(schema, field, values, empty, opts)}
    end)
  end

  defp restored_value(schema, field, values, empty, opts) do
    cond do
      Map.has_key?(values, field) -> Map.fetch!(values, field)
      Filter.excluded?(field, schema, opts) -> Map.get(empty, field)
      true -> nil
    end
  end

  defp schema_module(name) when is_binary(name) do
    # Event schemas are module names written by the application, so the set of atoms
    # created here is bounded by the schemas it audits.
    with true <- Regex.match?(@module_name, name),
         module = Module.concat([name]),
         fields when is_list(fields) <- Serializer.schema_fields(module),
         source when is_binary(source) <- module.__schema__(:source) do
      {:ok, module}
    else
      _ -> {:error, :unknown_schema}
    end
  end

  defp schema_module(_name), do: {:error, :unknown_schema}

  defp audit_opts(event, opts) do
    metadata =
      opts
      |> Keyword.get(:metadata, %{})
      |> Map.new()
      |> Map.put("reverted_event_id", event.id)

    opts
    |> Keyword.drop([:fields, :force, :return_audit])
    |> Keyword.merge(metadata: metadata, return_audit: true)
  end

  # Keys events by schema field. AuditTrailEx records field names and triggers record
  # column names; they differ for fields with a `:source` option. Keys that match no
  # field (e.g. a column the schema no longer has) are returned separately.
  defp normalize(schema, changes) do
    index =
      for field <- schema.__schema__(:fields),
          name <- [field, schema.__schema__(:field_source, field)],
          into: %{},
          do: {to_string(name), field}

    Enum.reduce(changes, {%{}, []}, fn {key, diff}, {known, unknown} ->
      case Map.fetch(index, key) do
        {:ok, field} -> {Map.put(known, field, diff), unknown}
        :error -> {known, [key | unknown]}
      end
    end)
  end

  # Fields Ecto sets on every update, such as `updated_at`, are left for Ecto to set
  # unless they are asked for.
  defp select_fields(schema, known, unknown, nil) do
    {Map.drop(known, autoupdate_fields(schema)), unknown}
  end

  defp select_fields(_schema, known, _unknown, fields) when is_list(fields) do
    case Enum.reject(fields, &Map.has_key?(known, &1)) do
      [] ->
        {Map.take(known, fields), []}

      missing ->
        raise ArgumentError,
              "fields #{inspect(missing)} were not changed by this event, " <>
                "it changed #{inspect(Map.keys(known))}"
    end
  end

  defp reject_fields_option!(opts, action) do
    if Keyword.has_key?(opts, :fields) do
      raise ArgumentError, "the :fields option only applies to update events, got #{action}"
    end
  end

  defp autoupdate_fields(schema) do
    Enum.flat_map(schema.__schema__(:autoupdate), fn {fields, _mfa} -> fields end)
  end

  # Redacted values were never stored, and values that no longer fit the field's type
  # cannot be loaded, so neither can be restored.
  defp check_revertible(schema, diffs, unknown, side, opts) do
    unrevertible =
      for {field, diff} <- diffs,
          redacted?(diff, opts) or match?({:error, _}, load_field(schema, field, diff[side])),
          do: field

    case Enum.sort(unrevertible) ++ Enum.sort(unknown) do
      [] -> :ok
      fields -> {:error, {:not_revertible, fields}}
    end
  end

  defp redacted?(diff, opts) do
    text = Keyword.get(opts, :redaction_text, @default_redaction_text)
    diff["from"] == text or diff["to"] == text
  end

  # A field conflicts when its current value is no longer the one the event recorded,
  # because it was changed again later.
  defp check_conflicts(schema, record, diffs, opts) do
    if Keyword.get(opts, :force, false) do
      :ok
    else
      recorded = load(schema, diffs, "to")

      conflicts =
        for {field, _diff} <- diffs,
            not Ecto.Type.equal?(
              schema.__schema__(:type, field),
              Map.get(record, field),
              Map.fetch!(recorded, field)
            ),
            do: field

      case conflicts do
        [] -> :ok
        fields -> {:error, {:conflict, Enum.sort(fields)}}
      end
    end
  end

  defp load(schema, diffs, side) do
    Map.new(diffs, fn {field, diff} ->
      {:ok, value} = load_field(schema, field, diff[side])
      {field, value}
    end)
  end

  # Values are stored as JSON, so they are loaded the way Ecto loads embedded schemas.
  defp load_field(schema, field, value) do
    source = to_string(schema.__schema__(:field_source, field))
    {:ok, schema |> Ecto.embedded_load(%{source => value}, :json) |> Map.fetch!(field)}
  rescue
    ArgumentError -> {:error, field}
  end

  defp fetch(repo, schema, event) do
    with {:ok, clauses} <- primary_key_clauses(schema, event.record_id) do
      query = schema |> where(^clauses) |> lock_row(repo)

      case repo.one(query) do
        nil -> {:error, :not_found}
        record -> {:ok, record}
      end
    end
  end

  defp check_absent(repo, schema, event) do
    case primary_key_clauses(schema, event.record_id) do
      {:ok, clauses} ->
        if repo.exists?(where(schema, ^clauses)), do: {:error, :already_exists}, else: :ok

      {:error, _} ->
        :ok
    end
  end

  # `record_id` joins composite primary keys with ":".
  defp primary_key_clauses(schema, record_id) do
    primary_key =
      case schema.__schema__(:primary_key) do
        [] -> raise ArgumentError, "#{inspect(schema)} has no primary key"
        primary_key -> primary_key
      end

    parts =
      case primary_key do
        [_] -> [record_id]
        _ -> String.split(record_id, ":", parts: length(primary_key))
      end

    if length(parts) == length(primary_key) do
      cast_primary_key(schema, Enum.zip(primary_key, parts))
    else
      {:error, :not_found}
    end
  end

  defp cast_primary_key(schema, fields_and_parts) do
    Enum.reduce_while(fields_and_parts, {:ok, []}, fn {field, part}, {:ok, clauses} ->
      case Ecto.Type.cast(schema.__schema__(:type, field), part) do
        {:ok, value} -> {:cont, {:ok, [{field, value} | clauses]}}
        _ -> {:halt, {:error, :not_found}}
      end
    end)
  end

  # Locks the row so it cannot change between the conflict check and the write.
  defp lock_row(query, repo) do
    if repo.__adapter__() in [Ecto.Adapters.Postgres, Ecto.Adapters.MyXQL] do
      lock(query, "FOR UPDATE")
    else
      query
    end
  end
end
