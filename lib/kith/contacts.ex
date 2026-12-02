defmodule Kith.Contacts do
  @moduledoc """
  The Contacts context — managing contacts, addresses, contact fields,
  relationships, tags, notes, documents, photos, and reference data.
  """

  import Ecto.Query, warn: false
  import Kith.Scope
  alias Kith.Accounts.OptionalFeatures
  alias Kith.Cache.Invalidation
  alias Kith.Contacts.Write
  alias Kith.DAV.Document, as: DAVDocument
  alias Kith.DAV.{FieldReconciler, Relationships, Store}
  alias Kith.Repo

  alias Kith.Contacts.{
    ActivityTypeCategory,
    Address,
    Avatar,
    AvatarProcessor,
    CallDirection,
    Contact,
    ContactField,
    ContactFieldType,
    Currency,
    Document,
    Emotion,
    Gender,
    ImmichCandidate,
    LifeEventType,
    Merge,
    MergeFields,
    MergeResolution,
    Note,
    PhoneFormatter,
    Photo,
    PhotoDeduplication,
    Relationship,
    RelationshipType,
    Tag
  }

  alias Kith.Activities.{Activity, Call}
  alias Kith.Imports.ContactCleanup
  alias Kith.Storage

  require Logger

  ## Contacts

  def list_contacts(account_id, opts \\ []) do
    order = Keyword.get(opts, :order_by, asc: :last_name, asc: :first_name)
    preloads = Keyword.get(opts, :preload, [])

    Contact
    |> scope_active(account_id)
    |> where([c], c.is_archived == false)
    |> order_by(^order)
    |> preload(^preloads)
    |> Repo.all()
  end

  def list_archived_contacts(account_id) do
    Contact
    |> scope_active(account_id)
    |> where([c], c.is_archived == true)
    |> order_by([c], asc: c.last_name, asc: c.first_name)
    |> Repo.all()
  end

  def list_trashed_contacts(account_id) do
    Contact
    |> scope_trashed(account_id)
    |> order_by([c], asc: c.last_name, asc: c.first_name)
    |> Repo.all()
  end

  @doc """
  Searches contacts by name, nickname, company, alias or contact-field value.

  ## Options

    * `:limit` - cap the rows the database returns (default: no cap)
    * `:preload_tags` - preload `:tags` on each result (default: `true`)
  """
  def search_contacts(account_id, query, opts \\ []) do
    search = "%#{String.replace(query, ~r/[%_\\]/, "\\\\\\0")}%"

    # `distinct([c], c.id)` forces `c.id` to the front of the generated
    # ORDER BY, so an alphabetical sort cannot live in the same query — it
    # would only ever break ties between rows sharing an id. Deduplicating in
    # a subquery frees the outer query to order by name, which is what makes
    # `:limit` meaningful: without it the cap returns the oldest matches
    # rather than the closest ones.
    matches =
      Contact
      |> scope_active(account_id)
      |> join(:left, [c], cf in ContactField, on: cf.contact_id == c.id)
      |> where(
        [c, cf],
        ilike(c.first_name, ^search) or
          ilike(c.last_name, ^search) or
          ilike(c.display_name, ^search) or
          ilike(c.nickname, ^search) or
          ilike(c.company, ^search) or
          ilike(cf.value, ^search) or
          fragment(
            "EXISTS (SELECT 1 FROM unnest(?) AS alias WHERE alias ILIKE ?)",
            c.aliases,
            ^search
          )
      )
      |> distinct([c], c.id)
      |> select([c], c)

    from(c in subquery(matches), order_by: [asc: c.display_name, asc: c.id])
    |> maybe_limit(Keyword.get(opts, :limit))
    |> maybe_preload_tags(Keyword.get(opts, :preload_tags, true))
    |> Repo.all()
  end

  defp maybe_limit(query, nil), do: query
  defp maybe_limit(query, n) when is_integer(n), do: limit(query, ^n)

  defp maybe_preload_tags(query, true), do: preload(query, [:tags])
  defp maybe_preload_tags(query, _falsy), do: query

  @doc """
  Lists contacts with cursor-based pagination.

  Returns `%{entries: [%Contact{}, ...], has_more: boolean}`.

  ## Options

    * `:limit` - page size (default 20)
    * `:after_cursor` - contact id to paginate after
    * `:order_by` - Ecto order_by clause (default `[asc: :display_name]`)
    * `:preload` - associations to preload (default `[:tags]`)
    * `:search` - search string to filter by name/company/fields
    * `:archived` - when `false`, exclude archived; when `true`, include all;
      when `:only`, return only archived contacts (default `false`)
    * `:deceased` - when `true`, include deceased contacts (default `false`)
    * `:favorites_only` - when `true`, only return favorites (default `false`)
    * `:tag_ids` - list of tag id strings to filter by (default `[]`)
  """
  def list_contacts_paginated(account_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)
    after_cursor = Keyword.get(opts, :after_cursor, nil)
    order = Keyword.get(opts, :order_by, asc: :display_name)
    preloads = Keyword.get(opts, :preload, [:tags])
    search = Keyword.get(opts, :search, "")
    show_archived = Keyword.get(opts, :archived, false)
    show_deceased = Keyword.get(opts, :deceased, false)
    favorites_only = Keyword.get(opts, :favorites_only, false)
    tag_ids = Keyword.get(opts, :tag_ids, [])

    query =
      Contact
      |> scope_active(account_id)
      |> paginated_search(search)
      |> paginated_filter_archived(show_archived)
      |> paginated_filter_deceased(show_deceased)
      |> paginated_filter_favorites(favorites_only)
      |> paginated_filter_tags(tag_ids)
      |> paginated_cursor(after_cursor)
      |> order_by(^order)
      |> limit(^(limit + 1))
      |> preload(^preloads)

    results = Repo.all(query)
    has_more = length(results) > limit
    entries = if has_more, do: Enum.take(results, limit), else: results

    %{entries: entries, has_more: has_more}
  end

  @doc """
  Lists contacts using Flop for sorting and pagination.

  Custom filters (search, archived, deceased, etc.) are applied via existing
  query helpers before handing off to Flop for sort + offset pagination.

  ## Options

    Same as `list_contacts_paginated/2` plus:
    * `:flop` - a `%Flop{}` struct or map for sort/pagination (required)
  """
  def list_contacts_flop(account_id, flop_params, opts \\ []) do
    search = Keyword.get(opts, :search, "")
    show_archived = Keyword.get(opts, :archived, false)
    show_deceased = Keyword.get(opts, :deceased, false)
    favorites_only = Keyword.get(opts, :favorites_only, false)
    tag_ids = Keyword.get(opts, :tag_ids, [])
    preloads = Keyword.get(opts, :preload, [:tags])

    query =
      Contact
      |> scope_active(account_id)
      |> paginated_search(search)
      |> paginated_filter_archived(show_archived)
      |> paginated_filter_deceased(show_deceased)
      |> paginated_filter_favorites(favorites_only)
      |> paginated_filter_tags(tag_ids)

    # Search/tag joins may produce multiple rows. Keep their DISTINCT ON order
    # inside a subquery so PostgreSQL cannot prepend contact IDs to Flop's
    # requested sort order. The outer schema also preserves tag preloads.
    query = from(c in Contact, where: c.id in subquery(select(query, [c], c.id)))
    query = preload(query, ^preloads)

    case Flop.validate_and_run(query, flop_params, for: Contact) do
      {:ok, {entries, meta}} -> {:ok, entries, meta}
      {:error, meta} -> {:error, meta}
    end
  end

  defp paginated_search(query, ""), do: query
  defp paginated_search(query, nil), do: query

  defp paginated_search(query, search) do
    pattern = "%#{String.replace(search, ~r/[%_\\]/, "\\\\\\0")}%"

    query
    |> join(:left, [c], cf in ContactField, on: cf.contact_id == c.id)
    |> where(
      [c, cf],
      ilike(c.first_name, ^pattern) or
        ilike(c.last_name, ^pattern) or
        ilike(c.display_name, ^pattern) or
        ilike(c.nickname, ^pattern) or
        ilike(c.company, ^pattern) or
        ilike(cf.value, ^pattern) or
        fragment(
          "EXISTS (SELECT 1 FROM unnest(?) AS alias WHERE alias ILIKE ?)",
          c.aliases,
          ^pattern
        )
    )
    |> exclude(:distinct)
    |> distinct([c], c.id)
  end

  defp paginated_filter_archived(query, :only) do
    where(query, [c], c.is_archived == true)
  end

  defp paginated_filter_archived(query, true), do: query

  defp paginated_filter_archived(query, false) do
    where(query, [c], c.is_archived == false)
  end

  defp paginated_filter_deceased(query, true), do: query

  defp paginated_filter_deceased(query, false) do
    where(query, [c], c.deceased == false)
  end

  defp paginated_filter_favorites(query, false), do: query

  defp paginated_filter_favorites(query, true) do
    where(query, [c], c.favorite == true)
  end

  defp paginated_filter_tags(query, []), do: query

  defp paginated_filter_tags(query, tag_ids) do
    int_ids =
      Enum.map(tag_ids, fn
        id when is_binary(id) -> String.to_integer(id)
        id when is_integer(id) -> id
      end)

    query
    |> join(:inner, [c], t in assoc(c, :tags))
    |> where([c, ..., t], t.id in ^int_ids)
    |> exclude(:distinct)
    |> distinct([c], c.id)
  end

  defp paginated_cursor(query, nil), do: query

  defp paginated_cursor(query, cursor) do
    where(query, [c], c.id > ^cursor)
  end

  def get_contact!(account_id, id) do
    Contact
    |> scope_to_account(account_id)
    |> Repo.get!(id)
  end

  def get_contact_names(ids) when is_list(ids) do
    Contact
    |> where([c], c.id in ^ids)
    |> select([c], {c.id, c.display_name})
    |> Repo.all()
    |> Map.new()
  end

  def create_contact(account_id, attrs) do
    Write.run(account_id, [], fn ->
      %Contact{account_id: account_id}
      |> Contact.create_changeset(attrs)
      |> reject_raw_avatar()
      |> Repo.insert()
      |> sync_derived_reminders(%Contact{})
    end)
  end

  def update_contact(%Contact{} = contact, attrs) do
    Write.run(contact.account_id, [contact.id], fn ->
      contact = Repo.get_by!(Contact, id: contact.id, account_id: contact.account_id)

      contact
      |> Contact.update_changeset(attrs)
      |> reject_raw_avatar()
      |> Repo.update()
      |> sync_derived_reminders(contact)
    end)
  end

  # Avatar assignment requires source validation and bounded processing. Merge
  # resolution uses its trusted changeset path to retain an existing rendition.
  defp reject_raw_avatar(changeset) do
    case Ecto.Changeset.fetch_change(changeset, :avatar) do
      {:ok, key} when not is_nil(key) ->
        Ecto.Changeset.add_error(changeset, :avatar, "must be selected from a processed photo")

      _ ->
        changeset
    end
  end

  # Every path that sets or clears a birthdate or first-met date (UI, REST API,
  # CardDAV, the Monica importer) goes through create_contact/2 or
  # update_contact/2. `old` is the contact before the write (`%Contact{}` on
  # create, whose dates are nil and whose opt-in is false).
  defp sync_derived_reminders({:ok, %Contact{} = new} = result, %Contact{} = old) do
    unless Write.origin() == :dav, do: sync_native_reminders(new, old)
    result
  end

  defp sync_derived_reminders(result, _old), do: result

  defp sync_native_reminders(new, old) do
    if new.birthdate != old.birthdate,
      do: log_sync_failure(:birthday, new, Kith.Reminders.sync_birthday(new))

    if {new.first_met_at, new.first_met_reminder} != {old.first_met_at, old.first_met_reminder},
      do: log_sync_failure(:first_met, new, Kith.Reminders.sync_first_met(new))

    :ok
  end

  defp log_sync_failure(_kind, _contact, {:ok, _}), do: :ok

  defp log_sync_failure(kind, contact, {:error, reason}) do
    Logger.warning(
      "[Contacts] #{kind} reminder sync failed for contact #{contact.id}: #{inspect(reason)}"
    )
  end

  def soft_delete_contact(%Contact{} = contact) do
    Write.run(contact.account_id, [contact.id], fn ->
      contact = Repo.get_by!(Contact, id: contact.id, account_id: contact.account_id)

      contact
      |> Contact.soft_delete_changeset()
      |> Repo.update()
    end)
    |> Invalidation.after_commit({:duplicate_cluster_count, contact.account_id})
  end

  def restore_contact(%Contact{} = contact) do
    Write.run(contact.account_id, [contact.id], fn ->
      contact = Repo.get_by!(Contact, id: contact.id, account_id: contact.account_id)

      contact
      |> Contact.restore_changeset()
      |> Repo.update()
    end)
    |> Invalidation.after_commit({:duplicate_cluster_count, contact.account_id})
  end

  def archive_contact(%Contact{} = contact) do
    Write.run(contact.account_id, [contact.id], fn ->
      contact = Repo.get_by!(Contact, id: contact.id, account_id: contact.account_id)

      contact
      |> Contact.archive_changeset(true)
      |> Repo.update()
    end)
  end

  def unarchive_contact(%Contact{} = contact) do
    Write.run(contact.account_id, [contact.id], fn ->
      contact = Repo.get_by!(Contact, id: contact.id, account_id: contact.account_id)

      contact
      |> Contact.archive_changeset(false)
      |> Repo.update()
    end)
  end

  def hard_delete_contact(%Contact{} = contact) do
    Write.run(contact.account_id, [contact.id], fn ->
      {:ok, hard_delete_locked(contact)}
    end)
    |> Invalidation.after_contact_removal(contact.account_id)
  end

  defp hard_delete_locked(contact) do
    Store.record_hard_delete(contact.account_id)

    from(c in Contact,
      where: c.id == ^contact.id and c.account_id == ^contact.account_id,
      lock: "FOR UPDATE"
    )
    |> Repo.one!()

    ContactCleanup.delete_for_contacts(contact.account_id, [contact.id])
    stage_contact_files(contact.account_id, [contact.id])

    case Repo.delete(contact) do
      {:ok, deleted} ->
        deleted

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  @doc """
  Bulk-deletes all trashed contacts in the given account and returns `{:ok, count}`.

  The DB read and bulk-delete are wrapped in a transaction so concurrent purge workers
  cannot interleave.
  """
  def empty_trash(account_id) do
    Avatar.with_cleanup(fn ->
      Store.transaction(account_id, fn ->
        Store.record_hard_delete(account_id)

        query =
          from(c in Contact, where: c.account_id == ^account_id and not is_nil(c.deleted_at))

        ids = Repo.all(from(c in query, order_by: c.id, select: c.id, lock: "FOR UPDATE"))
        ContactCleanup.delete_for_contacts(account_id, ids)
        owners = incoming_relationship_owner_ids(account_id, ids)
        stage_contact_files(account_id, ids)
        {count, _} = Repo.delete_all(from(c in query, where: c.id in ^ids))
        Store.touch(account_id, owners)
        count
      end)
    end)
    |> Invalidation.after_contact_removal(account_id)
  end

  defp stage_contact_files(account_id, ids) do
    photo_keys =
      Repo.all(
        from p in Photo,
          where: p.account_id == ^account_id and p.contact_id in ^ids,
          select: [p.storage_key, p.avatar_storage_key]
      )
      |> List.flatten()

    avatar_keys =
      Repo.all(
        from c in Contact, where: c.account_id == ^account_id and c.id in ^ids, select: c.avatar
      )

    Enum.each(Enum.uniq(photo_keys ++ avatar_keys), &Avatar.stage_retired/1)
    Storage.bust_usage_cache(account_id)
  end

  # Snapshot before FK cascades remove the incoming edges; the account lock is held.
  defp incoming_relationship_owner_ids(account_id, ids) do
    Repo.all(
      from(r in Relationship,
        where: r.account_id == ^account_id and r.related_contact_id in ^ids,
        distinct: true,
        select: r.contact_id
      )
    )
  end

  ## Addresses

  def list_addresses(contact_id) do
    from(a in Address, where: a.contact_id == ^contact_id)
    |> Repo.all()
  end

  def get_address!(account_id, id) do
    Address |> scope_to_account(account_id) |> Repo.get!(id)
  end

  def create_address(%Contact{} = contact, attrs) do
    Write.run(contact.account_id, [contact.id], fn ->
      result =
        %Address{contact_id: contact.id, account_id: contact.account_id}
        |> Address.changeset(attrs)
        |> Repo.insert()

      case result do
        {:ok, address} ->
          maybe_geocode_address(address)
          {:ok, address}

        error ->
          error
      end
    end)
  end

  def update_address(%Address{} = address, attrs) do
    Write.run(address.account_id, [address.contact_id], fn ->
      address = Write.reload_child!(address)

      result =
        address
        |> Address.changeset(attrs)
        |> Repo.update()

      case result do
        {:ok, updated} ->
          maybe_geocode_address(updated)
          {:ok, updated}

        error ->
          error
      end
    end)
  end

  def delete_address(%Address{} = address) do
    Write.run(address.account_id, [address.contact_id], fn ->
      address = Write.reload_child!(address)

      Repo.delete(address)
    end)
  end

  ## Contact Fields

  def list_contact_fields(contact_id) do
    from(cf in ContactField,
      where: cf.contact_id == ^contact_id,
      preload: [:contact_field_type],
      order_by: [asc: cf.contact_field_type_id]
    )
    |> Repo.all()
  end

  def get_contact_field!(account_id, id) do
    ContactField |> scope_to_account(account_id) |> Repo.get!(id)
  end

  @doc """
  Fetch a contact by ID without scope enforcement, for use by the
  Monica misc-data worker. The worker has already verified the contact
  belongs to an import the user authorized; we just need the row.

  Returns `nil` if not found.
  """
  def get_contact_for_misc(id) when is_integer(id) or is_binary(id) do
    Repo.get(Contact, id)
  end

  def create_contact_field(%Contact{} = contact, attrs, opts \\ []) do
    Write.run(contact.account_id, [contact.id], fn ->
      attrs =
        if Keyword.get(opts, :normalize, true) do
          maybe_normalize_phone(attrs)
        else
          attrs
        end

      %ContactField{contact_id: contact.id, account_id: contact.account_id}
      |> ContactField.changeset(attrs)
      |> Repo.insert()
    end)
  end

  def update_contact_field(%ContactField{} = field, attrs) do
    Write.run(field.account_id, [field.contact_id], fn ->
      field = Write.reload_child!(field)
      attrs = maybe_normalize_phone(attrs)

      field
      |> ContactField.changeset(attrs)
      |> Repo.update()
    end)
  end

  def delete_contact_field(%ContactField{} = field) do
    Write.run(field.account_id, [field.contact_id], fn ->
      field = Write.reload_child!(field)

      Repo.delete(field)
    end)
  end

  defp maybe_normalize_phone(attrs) do
    cft_id = attrs["contact_field_type_id"] || attrs[:contact_field_type_id]
    value = attrs["value"] || attrs[:value]

    with cft_id when not is_nil(cft_id) <- cft_id,
         %ContactFieldType{protocol: protocol} when protocol in ["tel", "tel:"] <-
           Repo.get(ContactFieldType, cft_id),
         value when is_binary(value) and value != "" <- value,
         {:ok, normalized} when not is_nil(normalized) <-
           PhoneFormatter.normalize(value) do
      if Map.has_key?(attrs, "value") do
        Map.put(attrs, "value", normalized)
      else
        Map.put(attrs, :value, normalized)
      end
    else
      _ -> attrs
    end
  end

  ## Tags

  def list_tags(account_id) do
    Tag
    |> scope_to_account(account_id)
    |> order_by([t], asc: t.name)
    |> Repo.all()
  end

  def create_tag(account_id, attrs) do
    changeset = Tag.changeset(%Tag{account_id: account_id}, attrs)

    if Ecto.Changeset.get_field(changeset, :account_id) == account_id,
      do: Repo.insert(changeset),
      else: {:error, :cross_account_write}
  end

  def update_tag(%Tag{} = tag, attrs) do
    Write.run(tag.account_id, [], fn ->
      Write.prepare(tag.account_id, Repo.all(tag_contact_ids(tag.id)))

      tag
      |> Tag.changeset(attrs)
      |> Repo.update()
    end)
  end

  def get_tag!(account_id, id) do
    Tag
    |> scope_to_account(account_id)
    |> Repo.get!(id)
  end

  def delete_tag(%Tag{} = tag) do
    Write.run(tag.account_id, [], fn ->
      Write.prepare(tag.account_id, Repo.all(tag_contact_ids(tag.id)))

      Repo.delete(tag)
    end)
  end

  def tag_contact(%Contact{account_id: account_id}, %Tag{account_id: tag_account_id})
      when account_id != tag_account_id, do: {:error, :cross_account_write}

  def tag_contact(%Contact{} = contact, %Tag{} = tag) do
    Write.run(contact.account_id, [contact.id], fn ->
      Repo.insert_all(
        "contact_tags",
        [%{contact_id: contact.id, tag_id: tag.id}],
        on_conflict: :nothing
      )
    end)
  end

  def untag_contact(%Contact{} = contact, %Tag{} = tag) do
    Write.run(contact.account_id, [contact.id], fn ->
      from(ct in "contact_tags",
        where: ct.contact_id == ^contact.id and ct.tag_id == ^tag.id
      )
      |> Repo.delete_all()
    end)
  end

  ## Relationships

  @doc """
  Lists all relationships for a contact (both forward and reverse).
  Returns tuples of {relationship, related_contact, display_name} where
  display_name is the forward or reverse relationship type name.
  """
  def list_relationships_for_contact(contact_id) do
    forward =
      from(r in Relationship,
        where: r.contact_id == ^contact_id,
        preload: [:related_contact, :relationship_type]
      )
      |> Repo.all()

    reverse =
      from(r in Relationship,
        where: r.related_contact_id == ^contact_id,
        preload: [:contact, :relationship_type]
      )
      |> Repo.all()

    relationship_views(forward, reverse)
  end

  defp relationship_views(forward, reverse) do
    forward =
      Enum.map(forward, fn r ->
        %{relationship: r, related_contact: r.related_contact, label: r.relationship_type.name}
      end)

    # Monica imports may store both directions. Prefer the explicit forward
    # label when that target is already represented.
    forward_contact_ids = MapSet.new(forward, & &1.related_contact.id)

    reverse =
      reverse
      |> Enum.map(fn r ->
        %{
          relationship: r,
          related_contact: r.contact,
          label: r.relationship_type.reverse_name
        }
      end)
      |> Enum.reject(&MapSet.member?(forward_contact_ids, &1.related_contact.id))

    forward ++ reverse
  end

  @doc false
  def export_relationships(%Contact{} = contact) do
    [contact] |> export_relationships() |> Map.fetch!(contact.id)
  end

  def export_relationships([]), do: %{}

  def export_relationships([%Contact{account_id: account_id} | _] = contacts) do
    ids = for contact <- contacts, contact.account_id == account_id, do: contact.id

    edges =
      from(r in Relationship,
        join: owner in Contact,
        on: owner.id == r.contact_id and owner.account_id == r.account_id,
        join: target in Contact,
        on: target.id == r.related_contact_id and target.account_id == r.account_id,
        join: type in RelationshipType,
        on: type.id == r.relationship_type_id,
        where: r.account_id == ^account_id,
        where: r.contact_id in ^ids or r.related_contact_id in ^ids,
        where: is_nil(owner.deleted_at) and is_nil(target.deleted_at),
        where: is_nil(type.account_id) or type.account_id == ^account_id,
        order_by: r.id,
        preload: [:relationship_type, contact: :dav, related_contact: :dav]
      )
      |> Repo.all()

    forward = Enum.group_by(edges, & &1.contact_id)
    reverse = Enum.group_by(edges, & &1.related_contact_id)

    Map.new(ids, fn id ->
      relationships =
        relationship_views(Map.get(forward, id, []), Map.get(reverse, id, []))
        |> Enum.map(fn view ->
          %{
            id: view.relationship.id,
            related_contact: view.related_contact,
            relationship_type: %{name: view.label}
          }
        end)

      {id, relationships}
    end)
  end

  def list_relationships(contact_id) do
    from(r in Relationship,
      where: r.contact_id == ^contact_id,
      preload: [:related_contact, :relationship_type]
    )
    |> Repo.all()
  end

  def get_relationship!(account_id, id) do
    Relationship |> scope_to_account(account_id) |> Repo.get!(id)
  end

  def create_relationship(%Contact{} = contact, attrs) do
    Write.run(contact.account_id, [contact.id], fn ->
      %Relationship{contact_id: contact.id, account_id: contact.account_id}
      |> Relationship.changeset(attrs)
      |> Repo.insert()
    end)
  end

  def delete_relationship(%Relationship{} = relationship) do
    Write.run(
      relationship.account_id,
      [relationship.contact_id, relationship.related_contact_id],
      fn ->
        relationship |> Write.reload_child!() |> Repo.delete()
      end
    )
  end

  ## Notes

  @doc """
  Lists notes for a contact. Filters out private notes not authored by current_user_id.
  """
  def list_notes(contact_id, current_user_id) do
    from(n in Note,
      where: n.contact_id == ^contact_id,
      where: n.is_private == false or n.author_id == ^current_user_id,
      order_by: [desc: n.inserted_at],
      preload: [:author]
    )
    |> Repo.all()
  end

  def get_note!(account_id, id, current_user_id) do
    note =
      Note
      |> scope_to_account(account_id)
      |> Repo.get!(id)

    if note.is_private and note.author_id != current_user_id do
      raise Ecto.NoResultsError, queryable: Note
    end

    note
  end

  @doc """
  Creates a note. `opts` may carry `:inserted_at` / `:updated_at` (import-only
  original timestamps). They are set on the struct, never cast from `attrs`.
  """
  def create_note(%Contact{} = contact, user_id, attrs, opts \\ []) do
    %Note{contact_id: contact.id, account_id: contact.account_id, author_id: user_id}
    |> put_note_timestamps(opts)
    |> Note.changeset(attrs)
    |> Repo.insert()
  end

  defp put_note_timestamps(note, opts) do
    Enum.reduce([:inserted_at, :updated_at], note, fn key, acc ->
      case Keyword.get(opts, key) do
        %DateTime{} = dt -> Map.put(acc, key, DateTime.truncate(dt, :second))
        _ -> acc
      end
    end)
  end

  def update_note(%Note{} = note, attrs) do
    note
    |> Note.changeset(attrs)
    |> Repo.update()
  end

  def toggle_note_favorite(%Note{} = note) do
    note
    |> Ecto.Changeset.change(favorite: !note.favorite)
    |> Repo.update()
  end

  def delete_note(%Note{} = note) do
    Repo.delete(note)
  end

  ## Documents

  def list_documents(contact_id) do
    from(d in Document, where: d.contact_id == ^contact_id, order_by: [desc: d.inserted_at])
    |> Repo.all()
  end

  def get_document!(account_id, id) do
    Document |> scope_to_account(account_id) |> Repo.get!(id)
  end

  # Media mutations normally commit here. A caller adding an enclosing
  # transaction must invalidate {:storage_usage, account_id} after its own commit
  # via Invalidation.after_commit/2; nested deletes are not commit hooks.
  def create_document(%Contact{} = contact, attrs) do
    %Document{contact_id: contact.id, account_id: contact.account_id}
    |> Document.changeset(attrs)
    |> Repo.insert()
    |> Invalidation.after_commit({:storage_usage, contact.account_id})
  end

  def delete_document(%Document{} = document) do
    Repo.delete(document)
    |> Invalidation.after_commit({:storage_usage, document.account_id})
  end

  ## Photos

  def list_photos(contact_id) do
    from(p in Photo, where: p.contact_id == ^contact_id, order_by: [desc: p.inserted_at])
    |> Repo.all()
  end

  def get_photo!(account_id, id) do
    Photo |> scope_to_account(account_id) |> Repo.get!(id)
  end

  @doc "Previews visual duplicate photo rows as {duplicate_id, survivor_id} pairs."
  def preview_photo_deduplication(%Contact{} = contact), do: PhotoDeduplication.preview(contact)

  @doc "Consolidates the previewed pairs if they still match the current gallery."
  def apply_photo_deduplication(%Contact{} = contact, proposal),
    do: PhotoDeduplication.apply_preview(contact, proposal)

  @doc "Stores source bytes or reuses the matching original for this contact."
  def store_photo(%Contact{} = contact, bytes, attrs, opts \\ []) when is_binary(bytes) do
    hash = Avatar.hash(bytes)

    Write.transaction(contact.account_id, fn ->
      case find_original_photo(contact, bytes, hash) do
        {:ok, %Photo{} = photo} -> reuse_original_photo!(photo, attrs, byte_size(bytes))
        {:ok, nil} -> {:created, insert_original_photo!(contact, bytes, attrs, hash, opts)}
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp reuse_original_photo!(photo, attrs, size) do
    changeset =
      Photo.changeset(
        %Photo{storage_key: photo.storage_key, file_size: size},
        Map.take(attrs, [:file_name, :content_type])
      )

    case Ecto.Changeset.apply_action(changeset, :insert) do
      {:ok, _} -> {:existing, photo}
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp find_original_photo(contact, bytes, hash) do
    originals =
      from p in Photo,
        where: p.account_id == ^contact.account_id and p.contact_id == ^contact.id

    case Repo.get_by(originals, content_hash: hash) do
      nil ->
        case find_legacy_original_photo(originals, bytes, hash) do
          {:ok, nil} -> {:ok, find_visual_original_photo(originals, bytes)}
          result -> result
        end

      photo ->
        {:ok, photo}
    end
  end

  defp find_legacy_original_photo(originals, bytes, hash) do
    originals
    |> where([p], is_nil(p.content_hash) and p.file_size == ^byte_size(bytes))
    |> order_by([p], asc: p.id)
    |> Repo.all()
    |> Enum.reduce_while({:ok, nil}, fn photo, acc ->
      case Storage.read(photo.storage_key) do
        {:ok, ^bytes} ->
          {:halt, Ecto.Changeset.change(photo, content_hash: hash) |> Repo.update()}

        {:ok, _other_bytes} ->
          {:cont, acc}

        {:error, reason} when reason in [:not_found, :enoent] ->
          {:cont, acc}

        {:error, {:http_error, 404, _}} ->
          {:cont, acc}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp find_visual_original_photo(originals, bytes) do
    with fingerprint when not is_nil(fingerprint) <- PhotoDeduplication.fingerprint(bytes) do
      originals
      |> order_by([p], asc: p.id)
      |> Repo.all()
      |> Enum.find(fn photo ->
        PhotoDeduplication.matches?(fingerprint, PhotoDeduplication.stored_fingerprint(photo))
      end)
    end
  end

  defp insert_original_photo!(contact, bytes, attrs, hash, opts) do
    size = byte_size(bytes)
    key = Storage.generate_key(contact.account_id, "photos", attrs.file_name)

    with :ok <- check_photo_quota(contact.account_id, size, opts),
         :ok <- Avatar.stage_created(key),
         {:ok, _} <- Storage.upload_binary(bytes, key),
         {:ok, photo} <-
           create_photo(contact, %{
             file_name: attrs.file_name,
             content_type: attrs.content_type,
             storage_key: key,
             file_size: size,
             content_hash: hash
           }) do
      photo
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp check_photo_quota(account_id, size, opts) do
    if Keyword.get(opts, :check_quota, false),
      do: Storage.check_storage_limit(account_id, size, fresh: true),
      else: :ok
  end

  def create_photo(%Contact{} = contact, attrs) do
    Write.run(contact.account_id, [contact.id], fn ->
      %Photo{contact_id: contact.id, account_id: contact.account_id}
      |> Photo.changeset(attrs)
      |> Repo.insert()
      |> invalidate_photo_usage(contact.account_id)
    end)
  end

  defp invalidate_photo_usage({:ok, _} = result, account_id) do
    Storage.bust_usage_cache(account_id)
    result
  end

  defp invalidate_photo_usage(result, _account_id), do: result

  def delete_photo(%Photo{} = photo) do
    Write.run(photo.account_id, [photo.contact_id], fn ->
      {:ok, delete_photo_locked(photo)}
    end)
  end

  defp delete_photo_locked(photo) do
    photo = Write.reload_child!(photo)
    contact = Repo.get_by!(Contact, id: photo.contact_id, account_id: photo.account_id)

    if avatar_photo?(contact, photo) do
      contact |> Ecto.Changeset.change(avatar: nil) |> Repo.update!()
    end

    deleted = Repo.delete!(photo)
    Avatar.stage_retired(photo.storage_key)
    Avatar.stage_retired(photo.avatar_storage_key)
    Storage.bust_usage_cache(photo.account_id)
    deleted
  end

  def avatar_photo?(%Contact{} = contact, %Photo{} = photo),
    do: Avatar.selected?(contact, photo)

  def set_avatar(%Contact{} = contact, %Photo{} = photo, opts \\ []),
    do: Avatar.set(contact, photo, opts)

  def clear_avatar(%Contact{} = contact) do
    Write.run(contact.account_id, [contact.id], fn ->
      contact = Store.lock(contact) || Repo.rollback(:not_found)
      {:ok, contact |> Ecto.Changeset.change(avatar: nil) |> Repo.update!()}
    end)
  end

  ## Reference Data

  def list_genders(account_id) do
    from(g in Gender,
      where: is_nil(g.account_id) or g.account_id == ^account_id,
      order_by: [asc: g.position, asc: g.name]
    )
    |> Repo.all()
  end

  def list_emotions(account_id) do
    from(e in Emotion,
      where: is_nil(e.account_id) or e.account_id == ^account_id,
      order_by: [asc: e.position, asc: e.name]
    )
    |> Repo.all()
  end

  def list_activity_type_categories(account_id) do
    from(a in ActivityTypeCategory,
      where: is_nil(a.account_id) or a.account_id == ^account_id,
      order_by: [asc: a.position, asc: a.name]
    )
    |> Repo.all()
  end

  def list_life_event_types(account_id) do
    from(l in LifeEventType,
      where: is_nil(l.account_id) or l.account_id == ^account_id,
      order_by: [asc: l.position, asc: l.name]
    )
    |> Repo.all()
  end

  def get_emotion!(account_id, id) do
    Emotion
    |> where([e], e.id == ^id)
    |> where([e], e.account_id == ^account_id)
    |> Repo.one!()
  end

  def create_emotion(account_id, attrs) do
    %Emotion{account_id: account_id}
    |> Emotion.changeset(attrs)
    |> Repo.insert()
  end

  def update_emotion(%Emotion{} = emotion, attrs) do
    emotion
    |> Emotion.changeset(attrs)
    |> Repo.update()
  end

  def delete_emotion(%Emotion{} = emotion) do
    Repo.delete(emotion)
  end

  def get_activity_type_category!(account_id, id) do
    ActivityTypeCategory
    |> where([a], a.id == ^id)
    |> where([a], a.account_id == ^account_id)
    |> Repo.one!()
  end

  def create_activity_type_category(account_id, attrs) do
    %ActivityTypeCategory{account_id: account_id}
    |> ActivityTypeCategory.changeset(attrs)
    |> Repo.insert()
  end

  def update_activity_type_category(%ActivityTypeCategory{} = atc, attrs) do
    atc
    |> ActivityTypeCategory.changeset(attrs)
    |> Repo.update()
  end

  def delete_activity_type_category(%ActivityTypeCategory{} = atc) do
    Repo.delete(atc)
  end

  def get_life_event_type!(account_id, id) do
    LifeEventType
    |> where([l], l.id == ^id)
    |> where([l], l.account_id == ^account_id)
    |> Repo.one!()
  end

  def create_life_event_type(account_id, attrs) do
    %LifeEventType{account_id: account_id}
    |> LifeEventType.changeset(attrs)
    |> Repo.insert()
  end

  def update_life_event_type(%LifeEventType{} = let, attrs) do
    let
    |> LifeEventType.changeset(attrs)
    |> Repo.update()
  end

  def delete_life_event_type(%LifeEventType{} = let) do
    Repo.delete(let)
  end

  def list_contact_field_types(account_id) do
    from(cft in ContactFieldType,
      where: is_nil(cft.account_id) or cft.account_id == ^account_id,
      order_by: [asc: cft.position, asc: cft.name]
    )
    |> Repo.all()
  end

  def list_relationship_types(account_id) do
    from(rt in RelationshipType,
      where: is_nil(rt.account_id) or rt.account_id == ^account_id,
      order_by: [asc: rt.position, asc: rt.name]
    )
    |> Repo.all()
  end

  def list_call_directions do
    from(cd in CallDirection, order_by: [asc: cd.position])
    |> Repo.all()
  end

  def list_currencies do
    from(c in Currency, order_by: [asc: c.code])
    |> Repo.all()
  end

  ## Immich Review

  @doc "Lists contacts needing Immich review for an account."
  def list_needs_review(account_id) do
    Contact
    |> where([c], c.account_id == ^account_id)
    |> where([c], c.immich_status == "needs_review")
    |> where([c], is_nil(c.deleted_at))
    |> order_by([c], asc: c.display_name)
    |> preload(:immich_candidates)
    |> Repo.all()
  end

  @doc "Returns count of contacts needing Immich review."
  def count_needs_review(account_id) do
    Contact
    |> where([c], c.account_id == ^account_id)
    |> where([c], c.immich_status == "needs_review")
    |> where([c], is_nil(c.deleted_at))
    |> Repo.aggregate(:count)
  end

  @doc "Returns count of contacts that have been scanned by Immich (non-nil immich_last_synced_at)."
  def count_immich_scanned(account_id) do
    Contact
    |> where([c], c.account_id == ^account_id)
    |> where([c], not is_nil(c.immich_last_synced_at))
    |> where([c], is_nil(c.deleted_at))
    |> Repo.aggregate(:count)
  end

  @doc "Returns count of contacts matched by Immich (status is needs_review or linked)."
  def count_immich_matched(account_id) do
    Contact
    |> where([c], c.account_id == ^account_id)
    |> where([c], c.immich_status in ["needs_review", "linked"])
    |> where([c], is_nil(c.deleted_at))
    |> Repo.aggregate(:count)
  end

  @doc """
  Confirms a link between a contact and an Immich person.
  Sets status to linked, stores person ID/URL, clears candidates.
  """
  def confirm_immich_link(%Contact{} = contact, immich_person_id, immich_person_url) do
    Ecto.Multi.new()
    |> Ecto.Multi.update(
      :contact,
      Contact.update_changeset(contact, %{
        immich_status: "linked",
        immich_person_id: immich_person_id,
        immich_person_url: immich_person_url
      })
    )
    |> Ecto.Multi.update_all(
      :clear_candidates,
      fn _ ->
        from(ic in ImmichCandidate,
          where: ic.contact_id == ^contact.id and ic.account_id == ^contact.account_id
        )
      end,
      set: [status: "accepted"]
    )
    |> Repo.transaction()
    |> case do
      {:ok, %{contact: contact}} -> {:ok, contact}
      {:error, :contact, changeset, _} -> {:error, changeset}
    end
  end

  @doc "Rejects a specific Immich candidate."
  def reject_immich_candidate(%ImmichCandidate{} = candidate) do
    candidate
    |> ImmichCandidate.changeset(%{status: "rejected"})
    |> Repo.update()
    |> case do
      {:ok, _} ->
        # If no pending candidates remain, set contact to unlinked
        pending_count =
          ImmichCandidate
          |> where([ic], ic.contact_id == ^candidate.contact_id)
          |> where([ic], ic.account_id == ^candidate.account_id)
          |> where([ic], ic.status == "pending")
          |> Repo.aggregate(:count)

        if pending_count == 0 do
          contact = Repo.get!(Contact, candidate.contact_id)

          contact
          |> Contact.update_changeset(%{immich_status: "unlinked"})
          |> Repo.update()
        else
          {:ok, candidate}
        end

      error ->
        error
    end
  end

  @doc "Unlinks a confirmed Immich connection from a contact."
  def unlink_immich(%Contact{} = contact) do
    Ecto.Multi.new()
    |> Ecto.Multi.update(
      :contact,
      Contact.update_changeset(contact, %{
        immich_status: "unlinked",
        immich_person_id: nil,
        immich_person_url: nil
      })
    )
    |> Ecto.Multi.delete_all(
      :clear_candidates,
      from(ic in ImmichCandidate,
        where: ic.contact_id == ^contact.id and ic.account_id == ^contact.account_id
      )
    )
    |> Repo.transaction()
    |> case do
      {:ok, %{contact: contact}} -> {:ok, contact}
      {:error, :contact, changeset, _} -> {:error, changeset}
    end
  end

  @doc "Lists pending Immich candidates for a contact."
  def list_pending_candidates(account_id, contact_id) do
    ImmichCandidate
    |> where([ic], ic.account_id == ^account_id)
    |> where([ic], ic.contact_id == ^contact_id)
    |> where([ic], ic.status == "pending")
    |> order_by([ic], desc: ic.suggested_at)
    |> Repo.all()
  end

  ## Genders CRUD

  @doc "Gets a gender by ID, scoped to account (includes global genders)."
  def get_gender!(account_id, id) do
    from(g in Gender,
      where: g.id == ^id,
      where: is_nil(g.account_id) or g.account_id == ^account_id
    )
    |> Repo.one!()
  end

  @doc "Creates a custom gender for the account."
  def create_gender(account_id, attrs) do
    %Gender{account_id: account_id}
    |> Gender.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Updates a custom gender. Cannot modify global genders (account_id IS NULL)."
  def update_gender(%Gender{account_id: nil}, _attrs), do: {:error, :global_read_only}

  def update_gender(%Gender{} = gender, attrs) do
    ids = Repo.all(from(c in Contact, where: c.gender_id == ^gender.id, select: c.id))

    gender
    |> Gender.changeset(attrs)
    |> Repo.update()
    |> touched(gender.account_id, ids)
  end

  @doc """
  Deletes a custom gender. Cannot delete global genders.
  Cannot delete if any contact in the account has this gender assigned.
  """
  def delete_gender(%Gender{account_id: nil}), do: {:error, :global_read_only}

  def delete_gender(%Gender{} = gender) do
    in_use? =
      Repo.exists?(
        from(c in Contact,
          where: c.gender_id == ^gender.id and c.account_id == ^gender.account_id
        )
      )

    if in_use? do
      {:error, :in_use}
    else
      Repo.delete(gender)
    end
  end

  @doc "Bulk updates position values for account-specific genders."
  def reorder_genders(account_id, ordered_ids) when is_list(ordered_ids) do
    Repo.transaction(fn ->
      ordered_ids
      |> Enum.with_index()
      |> Enum.each(fn {id, position} ->
        from(g in Gender,
          where: g.id == ^id and g.account_id == ^account_id
        )
        |> Repo.update_all(set: [position: position])
      end)
    end)
  end

  ## Relationship Types CRUD

  @doc "Gets a relationship type by ID, scoped to account (includes global)."
  def get_relationship_type!(account_id, id) do
    from(rt in RelationshipType,
      where: rt.id == ^id,
      where: is_nil(rt.account_id) or rt.account_id == ^account_id
    )
    |> Repo.one!()
  end

  @doc "Creates a custom relationship type for the account."
  def create_relationship_type(account_id, attrs) do
    %RelationshipType{account_id: account_id}
    |> RelationshipType.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Updates a custom relationship type. Cannot modify global types."
  def update_relationship_type(%RelationshipType{account_id: nil}, _attrs),
    do: {:error, :global_read_only}

  def update_relationship_type(%RelationshipType{} = rt, attrs) do
    ids =
      Repo.all(
        from(r in Relationship, where: r.relationship_type_id == ^rt.id, select: r.contact_id)
      )

    rt
    |> RelationshipType.changeset(attrs)
    |> Repo.update()
    |> touched(rt.account_id, ids)
  end

  @doc "Deletes a custom relationship type. Cannot delete global types or types in use."
  def delete_relationship_type(%RelationshipType{account_id: nil}),
    do: {:error, :global_read_only}

  def delete_relationship_type(%RelationshipType{} = rt) do
    in_use? =
      Repo.exists?(
        from(r in Relationship,
          where: r.relationship_type_id == ^rt.id and r.account_id == ^rt.account_id
        )
      )

    if in_use? do
      {:error, :in_use}
    else
      Repo.delete(rt)
    end
  end

  ## Contact Field Types CRUD

  @doc "Gets a contact field type by ID, scoped to account (includes global)."
  def get_contact_field_type!(account_id, id) do
    from(cft in ContactFieldType,
      where: cft.id == ^id,
      where: is_nil(cft.account_id) or cft.account_id == ^account_id
    )
    |> Repo.one!()
  end

  @doc "Creates a custom contact field type for the account."
  def create_contact_field_type(account_id, attrs) do
    %ContactFieldType{account_id: account_id}
    |> ContactFieldType.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Updates a custom contact field type. Cannot modify global types."
  def update_contact_field_type(%ContactFieldType{account_id: nil}, _attrs),
    do: {:error, :global_read_only}

  def update_contact_field_type(%ContactFieldType{} = cft, attrs) do
    ids =
      Repo.all(
        from(f in ContactField, where: f.contact_field_type_id == ^cft.id, select: f.contact_id)
      )

    cft
    |> ContactFieldType.changeset(attrs)
    |> Repo.update()
    |> touched(cft.account_id, ids)
  end

  @doc "Deletes a custom contact field type. Cannot delete global types or types in use."
  def delete_contact_field_type(%ContactFieldType{account_id: nil}),
    do: {:error, :global_read_only}

  def delete_contact_field_type(%ContactFieldType{} = cft) do
    in_use? =
      Repo.exists?(
        from(cf in ContactField,
          where: cf.contact_field_type_id == ^cft.id,
          join: c in Contact,
          on: cf.contact_id == c.id,
          where: c.account_id == ^cft.account_id
        )
      )

    if in_use? do
      {:error, :in_use}
    else
      Repo.delete(cft)
    end
  end

  @doc "Bulk updates position values for account-specific contact field types."
  def reorder_contact_field_types(account_id, ordered_ids) when is_list(ordered_ids) do
    Repo.transaction(fn ->
      ordered_ids
      |> Enum.with_index()
      |> Enum.each(fn {id, position} ->
        from(cft in ContactFieldType,
          where: cft.id == ^id and cft.account_id == ^account_id
        )
        |> Repo.update_all(set: [position: position])
      end)
    end)
  end

  ## Tags Management (Settings)

  @doc "Returns tags with contact counts, ordered by name."
  def list_tags_with_counts(account_id) do
    from(t in Tag,
      where: t.account_id == ^account_id,
      left_join: ct in "contact_tags",
      on: ct.tag_id == t.id,
      group_by: t.id,
      select: %{tag: t, count: count(ct.contact_id)},
      order_by: [asc: t.name]
    )
    |> Repo.all()
  end

  @doc "Returns the count of contacts with this tag."
  def tag_usage_count(%Tag{} = tag) do
    from(ct in "contact_tags", where: ct.tag_id == ^tag.id)
    |> Repo.aggregate(:count)
  end

  @doc "Renames a tag. Validates new name is unique per account (case-insensitive)."
  def rename_tag(%Tag{} = tag, new_name) do
    update_tag(tag, %{name: new_name})
  end

  @doc """
  Deletes a tag and removes it from all contacts (CASCADE handles join table).
  """
  def delete_tag_with_removal(%Tag{} = tag), do: delete_tag(tag)

  @doc """
  Merges source tag into target tag: moves all contact associations from
  source to target, then deletes source. Handles duplicates via ON CONFLICT.
  Uses Ecto.Multi for atomicity.
  """
  def merge_tags(account_id, %Tag{} = source, %Tag{} = target)
      when source.account_id != account_id or target.account_id != account_id,
      do: {:error, :cross_account_write}

  def merge_tags(_account_id, %Tag{id: id} = tag, %Tag{id: id}), do: {:ok, tag}

  def merge_tags(_account_id, %Tag{} = source, %Tag{} = target) do
    Write.run(source.account_id, [], fn ->
      Write.prepare(source.account_id, Repo.all(tag_contact_ids(source.id)))
      do_merge_tags(source, target)
    end)
  end

  defp do_merge_tags(source, target) do
    Ecto.Multi.new()
    |> Ecto.Multi.run(:move_associations, fn repo, _changes ->
      # Get all contact_ids associated with source tag
      source_contact_ids =
        from(ct in "contact_tags",
          where: ct.tag_id == ^source.id,
          select: ct.contact_id
        )
        |> repo.all()

      # Insert associations to target, ignoring duplicates
      entries =
        Enum.map(source_contact_ids, fn cid -> %{contact_id: cid, tag_id: target.id} end)

      if entries != [] do
        repo.insert_all("contact_tags", entries, on_conflict: :nothing)
      end

      {:ok, length(source_contact_ids)}
    end)
    |> Ecto.Multi.run(:delete_source_associations, fn repo, _changes ->
      {count, _} =
        from(ct in "contact_tags", where: ct.tag_id == ^source.id)
        |> repo.delete_all()

      {:ok, count}
    end)
    |> Ecto.Multi.delete(:delete_source, source)
    |> Repo.transaction()
    |> case do
      {:ok, %{delete_source: _tag}} -> {:ok, target}
      {:error, step, reason, _changes} -> {:error, {step, reason}}
    end
  end

  # -- Geocoding integration --

  require Logger

  defp maybe_geocode_address(%Address{} = address) do
    address_string = format_address_for_geocoding(address)

    if Kith.Geocoding.enabled?() and address_string != "" do
      Write.after_commit(fn -> start_geocoding(address, address_string) end)
    end
  end

  defp start_geocoding(address, address_string) do
    Task.Supervisor.start_child(Kith.TaskSupervisor, fn ->
      perform_geocode(address, address_string)
    end)
  end

  defp perform_geocode(address, address_string) do
    case Kith.Geocoding.geocode(address_string) do
      {:ok, %{lat: lat, lng: lng}} ->
        address
        |> Address.changeset(%{latitude: lat, longitude: lng})
        |> Repo.update()

      {:error, reason} ->
        Logger.warning("Geocoding failed for address #{address.id}: #{inspect(reason)}")
    end
  end

  defp format_address_for_geocoding(%Address{} = addr) do
    [addr.line1, addr.line2, addr.city, addr.province, addr.postal_code, addr.country]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.join(", ")
  end

  # ── Export Helpers ─────────────────────────────────────────────────────

  @doc """
  Gets a single contact by ID with optional preloads. Returns nil if not found
  or soft-deleted.
  """
  def get_contact(account_id, id, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [])

    Contact
    |> scope_active(account_id)
    |> preload(^preloads)
    |> Repo.get(id)
  end

  @doc """
  Returns a stream of all non-deleted contacts for an account.
  Must be called inside a `Repo.transaction/1`.
  """
  def stream_all_contacts(account_id, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [])

    Contact
    |> scope_active(account_id)
    |> order_by([c], asc: c.last_name, asc: c.first_name)
    |> stream_with_preloads(preloads)
  end

  @doc """
  Returns a stream of contacts matching the given IDs for an account.
  Must be called inside a `Repo.transaction/1`.
  """
  def stream_contacts_by_ids(account_id, ids, opts \\ []) do
    preloads = Keyword.get(opts, :preload, [])

    Contact
    |> scope_active(account_id)
    |> where([c], c.id in ^ids)
    |> order_by([c], asc: c.last_name, asc: c.first_name)
    |> stream_with_preloads(preloads)
  end

  defp stream_with_preloads(query, preloads) do
    query
    |> Repo.stream(max_rows: 100)
    |> Stream.chunk_every(100)
    |> Stream.flat_map(&Repo.preload(&1, preloads))
  end

  @doc """
  Returns the non-deleted contacts matching `ids` for an account.

  One round trip regardless of list length. Ids naming a contact in another
  account, a soft-deleted contact, or nothing at all are simply absent from
  the result.
  """
  def list_contacts_by_ids(account_id, ids) when is_list(ids) do
    Contact
    |> scope_active(account_id)
    |> where([c], c.id in ^ids)
    |> Repo.all()
  end

  @doc """
  Counts all non-deleted contacts for an account.
  """
  def count_contacts(account_id) do
    Contact
    |> scope_active(account_id)
    |> Repo.aggregate(:count)
  end

  @doc """
  Lists all non-deleted contacts with all sub-entities preloaded.
  Used for JSON export of small accounts.
  """
  def list_contacts_with_all(account_id) do
    Contact
    |> scope_active(account_id)
    |> order_by([c], asc: c.last_name, asc: c.first_name)
    |> preload([
      :addresses,
      :tags,
      :gender,
      contact_fields: :contact_field_type,
      notes: [],
      documents: [],
      photos: [],
      life_events: :life_event_type,
      calls: [:emotion, :call_direction],
      reminders: []
    ])
    |> Repo.all()
  end

  # ── Import Helpers ─────────────────────────────────────────────────────

  @doc """
  Checks if a contact with the given email or name already exists in the account.
  Returns true if a duplicate is found.
  """
  def contact_exists?(_account_id, {:error, _reason}), do: false

  def contact_exists?(account_id, %{} = attrs) do
    emails = Map.get(attrs, :emails, [])
    first_name = Map.get(attrs, :first_name)
    last_name = Map.get(attrs, :last_name)

    email_values = Enum.map(emails, & &1.value) |> Enum.reject(&is_nil/1)

    query =
      Contact
      |> scope_active(account_id)

    email_match =
      if email_values != [] do
        from(c in query,
          join: cf in ContactField,
          on: cf.contact_id == c.id,
          join: cft in ContactFieldType,
          on: cf.contact_field_type_id == cft.id,
          where: cft.protocol == "mailto" and cf.value in ^email_values
        )
        |> Repo.exists?()
      else
        false
      end

    name_match =
      if first_name && last_name do
        from(c in query,
          where:
            fragment("LOWER(?)", c.first_name) == ^String.downcase(first_name) and
              fragment("LOWER(?)", c.last_name) == ^String.downcase(last_name)
        )
        |> Repo.exists?()
      else
        false
      end

    email_match || name_match
  end

  @doc """
  Creates a contact from parsed vCard data. Used by the import flow.
  Does not create birthday reminders (intentional for bulk import).
  """
  def import_contact(_account_id, {:error, reason}), do: {:error, reason}

  def import_contact(account_id, %{} = parsed) do
    Avatar.with_cleanup(fn ->
      Store.transaction(account_id, fn -> import_contact_locked(account_id, parsed) end)
    end)
  end

  defp import_contact_locked(account_id, parsed) do
    contact_attrs = %{
      first_name: parsed.first_name,
      last_name: parsed.last_name,
      nickname: parsed.nickname,
      birthdate: parsed.birthdate,
      birthdate_year_unknown: Map.get(parsed, :birthdate_year_unknown, false),
      company: parsed.company,
      occupation: parsed.occupation,
      description: parsed.description,
      account_id: account_id
    }

    contact =
      %Contact{}
      |> Contact.create_changeset(contact_attrs)
      |> Ecto.Changeset.put_change(:account_id, account_id)
      |> insert_or_rollback()

    # Create email contact fields
    create_imported_contact_fields(contact, account_id, parsed.emails, "mailto")

    # Create phone contact fields
    create_imported_contact_fields(contact, account_id, parsed.phones, "tel")

    # Create URL contact fields
    create_imported_contact_fields(contact, account_id, parsed.urls, "https")

    # Create addresses
    Enum.each(parsed.addresses, fn addr ->
      %Address{}
      |> Address.changeset(Map.merge(addr, %{contact_id: contact.id, account_id: account_id}))
      |> insert_or_rollback()
    end)

    if photo = Map.get(parsed, :photo) do
      maybe_import_vcard_photo(contact, photo)
    end

    Store.touch(account_id, [contact.id])
    Repo.reload!(contact)
  end

  defp create_imported_contact_fields(contact, account_id, fields, protocol) do
    # Find the first contact field type matching the protocol.
    # Seeds store protocols with scheme separator (e.g., "mailto:", "tel:", "https://")
    # while code passes bare scheme names ("mailto", "tel", "https"), so use LIKE.
    protocol_pattern = protocol <> "%"

    field_type =
      ContactFieldType
      |> where([t], like(t.protocol, ^protocol_pattern))
      |> where([t], is_nil(t.account_id) or t.account_id == ^account_id)
      |> order_by([t], asc: t.position)
      |> limit(1)
      |> Repo.one()

    if field_type do
      # A blank value (`EMAIL:`) is skipped; an unstorable one rolls back the
      # caller's transaction instead of raising.
      now = DateTime.utc_now(:second)

      fields
      |> Enum.reject(fn %{value: value} -> is_nil(value) or String.trim(value) == "" end)
      |> Enum.map(&contact_field_row(&1, contact.id, account_id, field_type.id, now))
      |> Enum.chunk_every(2000)
      |> Enum.each(&Repo.insert_all(ContactField, &1))
    end
  end

  defp contact_field_row(%{value: value, label: label}, contact_id, account_id, type_id, now) do
    changeset =
      ContactField.changeset(%ContactField{}, %{
        value: value,
        label: label,
        contact_id: contact_id,
        account_id: account_id,
        contact_field_type_id: type_id
      })

    if changeset.valid? do
      changeset
      |> Ecto.Changeset.apply_changes()
      |> Map.take([:value, :label, :contact_id, :account_id, :contact_field_type_id])
      |> Map.merge(%{inserted_at: now, updated_at: now})
    else
      Repo.rollback(changeset)
    end
  end

  defp insert_or_rollback(changeset) do
    case Repo.insert(changeset) do
      {:ok, record} -> record
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc """
  Replaces all contact fields and addresses for a contact with data from
  a parsed vCard. Used by the CardDAV server where PUT replaces the entire
  resource representation.

  `nested_data` should contain `:emails`, `:phones`, `:urls`, `:addresses` lists,
  each with `%{value: ..., label: ...}` entries (addresses have full address maps).
  """
  def replace_contact_children(contact, account_id, nested_data) do
    Write.run(account_id, [contact.id], fn ->
      do_replace_contact_children(contact, account_id, nested_data)
    end)
  end

  defp do_replace_contact_children(contact, account_id, nested_data) do
    Repo.transaction(fn ->
      if contact.account_id != account_id, do: Repo.rollback(:cross_account_write)

      contact =
        Repo.get_by!(Contact, id: contact.id, account_id: account_id) |> Repo.preload(:dav)

      # Keep native-only fields and unchanged rows (including native type ids
      # and address geocoding) that a DAV client cannot reconstruct.
      FieldReconciler.replace(contact, nested_data)

      # Tags (CATEGORIES)
      if Map.has_key?(nested_data, :categories) do
        replace_contact_tags(contact, account_id, Map.get(nested_data, :categories, []))
      end

      # Relationships (RELATED)
      if Map.has_key?(nested_data, :related) do
        replace_contact_relationships(contact, account_id, Map.get(nested_data, :related, []))
      end

      # PHOTO replaces selection, never the private source photo collection.
      replace_dav_avatar(contact, Map.get(nested_data, :photo))

      if raw = Map.get(nested_data, :dav_document) do
        current = Repo.reload!(contact)

        current =
          %{current | dav: contact.dav}
          |> Repo.preload(List.delete(dav_preloads(), :dav), force: true)

        document = DAVDocument.accept(current, Map.get(nested_data, :dav_parsed_document, raw))
        Write.stage_document(account_id, current, document)
      end

      :ok
    end)
    # CardDAV photo import calls create_photo inside this transaction. The outer
    # owner must invalidate after its commit, when the inserted bytes are visible.
    |> Invalidation.after_commit({:storage_usage, account_id})
  end

  defp replace_dav_avatar(contact, photo) do
    case photo do
      %{url: _} -> clear_avatar(contact)
      nil -> if contact.avatar, do: clear_avatar(contact), else: :ok
      photo -> maybe_import_vcard_photo(contact, photo)
    end
  end

  # ── Tag sync (CATEGORIES) ──────────────────────────────────────────

  defp replace_contact_tags(contact, account_id, category_names) do
    incoming = category_names |> Enum.reject(&(String.trim(&1) == "")) |> Enum.uniq()

    existing =
      Repo.all(
        from t in Tag,
          join: ct in "contact_tags",
          on: ct.tag_id == t.id,
          where: ct.contact_id == ^contact.id and t.account_id == ^account_id,
          select: {t.id, t.name}
      )

    removed = for {id, name} <- existing, name not in incoming, do: id

    from(ct in "contact_tags", where: ct.contact_id == ^contact.id and ct.tag_id in ^removed)
    |> Repo.delete_all()

    Enum.each(incoming, fn name ->
      tag = find_or_create_tag!(account_id, name)

      Repo.insert_all(
        "contact_tags",
        [%{contact_id: contact.id, tag_id: tag.id}],
        on_conflict: :nothing
      )
    end)
  end

  defp find_or_create_tag!(account_id, name) do
    case Repo.one(
           from(t in Tag, where: t.account_id == ^account_id and t.name == ^name, limit: 1)
         ) do
      nil ->
        case create_tag(account_id, %{"name" => name}) do
          {:ok, tag} ->
            tag

          {:error, changeset} ->
            # A uniqueness race can reuse the row; validation failures must
            # reject the entire PUT instead of raising after partial writes.
            Repo.one(from(t in Tag, where: t.account_id == ^account_id and t.name == ^name)) ||
              Repo.rollback(changeset)
        end

      tag ->
        tag
    end
  end

  # ── Relationship sync (RELATED) ────────────────────────────────────

  defp replace_contact_relationships(contact, _account_id, related_entries) do
    case Relationships.reconcile(contact, related_entries) do
      {:ok, %{affected_contact_ids: ids}} -> Store.touch(contact.account_id, ids)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # ── Photo import (PHOTO) ───────────────────────────────────────────

  defp maybe_import_vcard_photo(_contact, nil), do: :ok

  defp maybe_import_vcard_photo(contact, %{
         data: b64_data,
         content_type: ct,
         encoding: :base64
       }) do
    max_bytes = Application.get_env(:kith, :max_vcard_photo_bytes, 2 * 1024 * 1024)

    with {:ok, binary} <- Base.decode64(String.replace(b64_data, ~r/\s/, "")),
         true <- byte_size(binary) <= max_bytes do
      if Avatar.current_bytes?(contact, binary),
        do: :ok,
        else: import_avatar_bytes(contact, binary, ct)
    else
      _ -> Repo.rollback(:invalid_photo)
    end
  end

  defp maybe_import_vcard_photo(_contact, _photo),
    do: Repo.rollback(:unsupported_photo)

  defp import_avatar_bytes(contact, binary, ct) do
    attrs = %{file_name: "carddav-photo#{photo_extension(ct)}", content_type: ct}

    with {:ok, _} <- AvatarProcessor.prepare(binary),
         {:ok, {_disposition, photo}} <- store_photo(contact, binary, attrs, check_quota: true),
         {:ok, _} <- set_avatar(contact, photo) do
      :ok
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp photo_extension("image/jpeg"), do: ".jpg"
  defp photo_extension("image/png"), do: ".png"
  defp photo_extension("image/gif"), do: ".gif"
  defp photo_extension("image/webp"), do: ".webp"
  defp photo_extension(_), do: ".jpg"

  @doc false
  def export_preloads, do: [:gender | dav_preloads()]

  def dav_preloads do
    [
      :dav,
      :addresses,
      :tags,
      contact_fields: :contact_field_type,
      relationships: [:relationship_type, related_contact: :dav]
    ]
  end

  # ── Contact Merge ──────────────────────────────────────────────────────

  @doc """
  Merges `loser_ids` into `survivor_id`, applying `resolution`.

  See `Kith.Contacts.MergeResolution` for how a resolution is produced.
  `resolution` may include an optional `:unchecked_ids` key (default `[]`)
  naming every candidate contact the caller's UI presented but the user did
  not include in this merge — see `Kith.Contacts.Merge.run/4` for what
  omitting it costs.

  Returns `{:ok, contact}` or `{:error, reason}`, where `reason` is one of
  `:not_found`, `:trashed`, `:different_accounts`, `:survivor_in_losers`,
  `:no_losers`, `{:unknown_value, field}`, `{:unknown_field, field}`,
  `{:not_clearable, field}`, `{:unknown_drop, key}`, or `{:invalid_fields, changeset}`.
  """
  # Merge.run owns the production outer transaction. A future caller wrapping
  # this in another transaction owns post-commit invalidation of both keys too.
  # DuplicateAutomerge's existing dry-run outer transaction always rolls back.
  def merge_cluster(scope, survivor_id, loser_ids, resolution) do
    case Merge.run(scope, survivor_id, loser_ids, resolution) do
      {:ok, contact} = result ->
        Invalidation.after_contact_removal(result, contact.account_id)

      error ->
        error
    end
  end

  @doc """
  Names for the association ids `members` hold, as `%{field => %{id => name}}`.

  Design spec §3, "Association ids": a merge screen renders the associated
  record's name, never the raw id. Covers only the three association columns
  in `Kith.Contacts.MergeFields.choice_fields/0`; ids with no surviving row
  are simply absent, and the caller falls back to the id.

  `first_met_through_id` may point at any contact in the account, not only a
  cluster member, so it is looked up rather than read off `members`.
  """
  def merge_association_labels([]), do: empty_association_labels()

  def merge_association_labels([%Contact{} | _] = members) do
    account_id = hd(members).account_id

    %{
      gender_id: label_map(Gender, ids_held(members, :gender_id), :name),
      currency_id: label_map(Currency, ids_held(members, :currency_id), :name),
      first_met_through_id:
        Contact
        |> where([c], c.account_id == ^account_id)
        |> label_map(ids_held(members, :first_met_through_id), :display_name)
    }
  end

  defp empty_association_labels,
    do: %{gender_id: %{}, currency_id: %{}, first_met_through_id: %{}}

  defp ids_held(members, field) do
    members |> Enum.map(&Map.fetch!(&1, field)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  defp label_map(_queryable, [], _name_field), do: %{}

  defp label_map(queryable, ids, name_field) do
    from(r in queryable, where: r.id in ^ids, select: {r.id, field(r, ^name_field)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Merges `non_survivor_id` into `survivor_id`.

  Retained for the Monica CRM importer (`Kith.Imports.Sources.MonicaAPI`) —
  the merge wizard this once served and the REST API's `/api/contacts/merge`
  endpoint have both moved onto `MergeResolution.resolve/1` and
  `merge_cluster/4` directly. `field_choices` uses the old
  `%{"field" => "survivor" | "non_survivor"}` shape; everything not named is
  resolved by `legacy_resolution_fields/2` — see there for how a survivor's
  existing value is protected — before `field_choices` overrides are applied
  on top.
  """
  def merge_contacts(survivor_id, non_survivor_id, field_choices \\ %{}) do
    with {:ok, survivor} <- fetch_active_contact(survivor_id),
         {:ok, non_survivor} <- fetch_active_contact(non_survivor_id),
         :ok <- validate_merge(survivor, non_survivor) do
      scope = Kith.Accounts.Scope.system_for_account_id(survivor.account_id)

      fields =
        survivor
        |> legacy_resolution_fields(non_survivor)
        |> apply_legacy_choices(survivor, non_survivor, field_choices)

      merge_cluster(scope, survivor.id, [non_survivor.id], %{fields: fields, drop: %{}})
    end
  end

  @doc """
  Resolves a two-contact legacy merge via `Kith.Contacts.MergeResolution`,
  then protects the survivor's own values: for every
  `MergeFields.choice_fields/0` entry the survivor already holds a non-nil
  value for, that value wins over whatever the resolver's conflict-default
  picked — a survivor's existing value is never silently overridden, only
  gap-filled when the survivor has none (design spec §6).

  The one exception is a field the resolver cleared because it pointed back
  at a member being merged away (e.g. `first_met_through_id` referencing
  `loser`) — restoring the survivor's raw value there would leave the field
  pointing at a contact about to be soft-deleted, so the resolver's `:clear`
  is left standing instead (design spec scenario D4).

  A date's year-unknown flag follows whichever date survives this protection:
  restoring the survivor's `birthdate` also restores the survivor's
  `birthdate_year_unknown`, so a gap-filled placeholder year is never marked
  as a known one.

  Shared by the legacy `merge_contacts/3` shim (now only used by the Monica
  CRM importer) and the REST API merge endpoint, so the two two-contact
  callers stay consistent with the cluster merge engine's conflict
  resolution.
  """
  def legacy_resolution_fields(survivor, loser) do
    fields =
      [survivor, loser]
      |> MergeResolution.resolve(survivor.id)
      |> Map.fetch!(:fields)

    member_ids = [survivor.id, loser.id]

    MergeFields.choice_fields()
    |> Enum.reduce(fields, fn field, acc ->
      keep_survivor_value(acc, field, Map.fetch!(survivor, field), member_ids)
    end)
    |> keep_survivor_coupled_flags(survivor)
  end

  # `keep_survivor_value/4` may have just restored the survivor's date over the
  # resolver's pick, in which case the flag the resolver attached describes the
  # *other* date. Re-derive each flag from whichever date actually survived.
  defp keep_survivor_coupled_flags(fields, survivor) do
    Enum.reduce(MergeFields.coupled_fields(), fields, fn {date_field, flag_field}, acc ->
      survivor_date = Map.fetch!(survivor, date_field)

      if not is_nil(survivor_date) and Map.get(acc, date_field) == survivor_date do
        Map.put(acc, flag_field, Map.fetch!(survivor, flag_field))
      else
        acc
      end
    end)
  end

  # The survivor holds nothing here, so whatever the resolver produced stands
  # (that is the gap fill). A value the resolver cleared because it points at a
  # member being merged away also stands cleared — restoring it would leave the
  # field referencing a contact about to be soft-deleted.
  defp keep_survivor_value(fields, _field, nil, _member_ids), do: fields

  defp keep_survivor_value(fields, field, value, member_ids) do
    if Map.get(fields, field) == :clear and value in member_ids do
      fields
    else
      Map.put(fields, field, value)
    end
  end

  # Iterates the known field registry rather than the caller-supplied
  # `choices` map, and never converts a client-controlled key to an atom —
  # the wizard's "choose-field" LiveView event puts the raw client string
  # into `field_choices` with no allowlist, so a crafted/unknown field name
  # must be silently dropped rather than crashing the merge (and the
  # LiveView process) on `String.to_existing_atom/1`. Coupled flags are not
  # choice fields, so a choice naming one is dropped here too — writing
  # `:clear` to a `null: false` boolean raises inside the transaction.
  #
  # An explicit choice pins that contact's value even when it is nil (the
  # user asked for the field to be empty); a field with no choice keeps
  # whatever the resolver produced, which is what gap-fills the survivor.
  # Choosing a date also pins that same contact's year-unknown flag: to the
  # user the two are one value.
  defp apply_legacy_choices(fields, survivor, non_survivor, choices) do
    Enum.reduce(MergeFields.choice_fields(), fields, fn field, acc ->
      case Map.get(choices, Atom.to_string(field)) do
        "non_survivor" -> pin_choice(acc, field, non_survivor)
        "survivor" -> pin_choice(acc, field, survivor)
        _ -> acc
      end
    end)
  end

  defp pin_choice(fields, field, contact) do
    fields = Map.put(fields, field, clearable_value(Map.fetch!(contact, field)))

    case List.keyfind(MergeFields.coupled_fields(), field, 0) do
      {^field, flag_field} -> Map.put(fields, flag_field, Map.fetch!(contact, flag_field))
      nil -> fields
    end
  end

  # Only `nil` means "unset". A `false` is a value, and coercing it to
  # `:clear` writes NULL to a `null: false` column.
  defp clearable_value(nil), do: :clear
  defp clearable_value(value), do: value

  defp fetch_active_contact(id) do
    contact = Repo.get(Contact, id)

    cond do
      is_nil(contact) -> {:error, :not_found}
      contact.deleted_at != nil -> {:error, :trashed}
      true -> {:ok, contact}
    end
  end

  defp validate_merge(survivor, non_survivor) do
    cond do
      survivor.id == non_survivor.id -> {:error, :same_contact}
      survivor.account_id != non_survivor.account_id -> {:error, :different_accounts}
      true -> :ok
    end
  end

  @doc """
  Returns a dry-run preview of what a merge would do.
  Does NOT modify any data.
  """
  def merge_preview(survivor_id, non_survivor_id) do
    with {:ok, survivor} <- fetch_active_contact(survivor_id),
         {:ok, non_survivor} <- fetch_active_contact(non_survivor_id),
         :ok <- validate_merge(survivor, non_survivor) do
      alias Kith.Activities.{Call, LifeEvent}

      notes_count =
        Repo.aggregate(from(n in Note, where: n.contact_id == ^non_survivor.id), :count)

      activities_count =
        Repo.aggregate(
          from(ac in "activity_contacts",
            where: ac.contact_id == ^non_survivor.id,
            select: count()
          ),
          :count
        )

      calls_count =
        Repo.aggregate(from(c in Call, where: c.contact_id == ^non_survivor.id), :count)

      life_events_count =
        Repo.aggregate(from(le in LifeEvent, where: le.contact_id == ^non_survivor.id), :count)

      documents_count =
        Repo.aggregate(from(d in Document, where: d.contact_id == ^non_survivor.id), :count)

      photos_count =
        Repo.aggregate(from(p in Photo, where: p.contact_id == ^non_survivor.id), :count)

      addresses_count =
        Repo.aggregate(from(a in Address, where: a.contact_id == ^non_survivor.id), :count)

      contact_fields_count =
        Repo.aggregate(
          from(cf in ContactField, where: cf.contact_id == ^non_survivor.id),
          :count
        )

      reminders_count =
        Repo.aggregate(
          from(r in Kith.Reminders.Reminder, where: r.contact_id == ^non_survivor.id),
          :count
        )

      # Tags on non-survivor not on survivor
      survivor_tag_ids =
        from(ct in "contact_tags",
          where: ct.contact_id == ^survivor.id,
          select: ct.tag_id
        )
        |> Repo.all()

      tags_to_merge =
        from(ct in "contact_tags",
          where: ct.contact_id == ^non_survivor.id and ct.tag_id not in ^survivor_tag_ids,
          select: count()
        )
        |> Repo.one()

      tags_duplicate =
        from(ct in "contact_tags",
          where: ct.contact_id == ^non_survivor.id and ct.tag_id in ^survivor_tag_ids,
          select: count()
        )
        |> Repo.one()

      # Relationship analysis
      {rels_to_remap, rels_to_dedup} = analyze_relationships(survivor, non_survivor)

      {:ok,
       %{
         notes: notes_count,
         activities: activities_count,
         calls: calls_count,
         life_events: life_events_count,
         documents: documents_count,
         photos: photos_count,
         addresses: addresses_count,
         contact_fields: contact_fields_count,
         reminders: reminders_count,
         tags_to_merge: tags_to_merge,
         tags_duplicate: tags_duplicate,
         relationships_to_remap: length(rels_to_remap),
         relationships_to_dedup: length(rels_to_dedup),
         duplicate_relationships: rels_to_dedup
       }}
    end
  end

  defp analyze_relationships(survivor, non_survivor) do
    non_survivor_rels =
      from(r in Relationship,
        where: r.contact_id == ^non_survivor.id or r.related_contact_id == ^non_survivor.id,
        preload: [:relationship_type, :contact, :related_contact]
      )
      |> Repo.all()

    survivor_rels =
      from(r in Relationship,
        where: r.contact_id == ^survivor.id or r.related_contact_id == ^survivor.id
      )
      |> Repo.all()

    # Find exact duplicates (same related party + same type after remapping)
    survivor_rel_keys =
      Enum.map(survivor_rels, fn r ->
        {normalize_rel_contact(r, survivor.id), r.relationship_type_id}
      end)
      |> MapSet.new()

    {to_dedup, to_remap} =
      Enum.split_with(non_survivor_rels, fn r ->
        remapped_other = normalize_rel_contact_for_merge(r, non_survivor.id, survivor.id)
        key = {remapped_other, r.relationship_type_id}
        MapSet.member?(survivor_rel_keys, key) || remapped_other == survivor.id
      end)

    {to_remap, to_dedup}
  end

  defp normalize_rel_contact(rel, contact_id) do
    if rel.contact_id == contact_id, do: rel.related_contact_id, else: rel.contact_id
  end

  defp normalize_rel_contact_for_merge(rel, non_survivor_id, survivor_id) do
    other = normalize_rel_contact(rel, non_survivor_id)
    if other == survivor_id, do: survivor_id, else: other
  end

  # ── Dashboard helpers ──────────────────────────────────────────────────

  @doc "Returns the last N contacts modified (by updated_at), preloading tags."
  def recent_contacts(account_id, limit \\ 5) do
    Contact
    |> scope_active(account_id)
    |> where([c], c.is_archived == false)
    |> order_by([c], desc: c.updated_at)
    |> limit(^limit)
    |> preload(:tags)
    |> Repo.all()
  end

  @doc "Returns total active (non-archived, non-trashed) contact count."
  def contact_count(account_id) do
    Contact
    |> scope_active(account_id)
    |> where([c], c.is_archived == false)
    |> Repo.aggregate(:count)
  end

  @doc "Returns total note count for an account."
  def note_count(account_id) do
    Note
    |> where([n], n.account_id == ^account_id)
    |> Repo.aggregate(:count)
  end

  @doc "Returns recent notes/activities/calls across all contacts for the activity feed."
  def recent_activity(account_id, limit \\ 10) do
    notes_query =
      from n in Note,
        where: n.account_id == ^account_id,
        select: %{
          id: n.id,
          type: "note",
          contact_id: n.contact_id,
          title: fragment("substring(? from 1 for 100)", n.body),
          occurred_at: n.inserted_at,
          inserted_at: n.inserted_at
        }

    activities_query =
      from a in Activity,
        join: ac in "activity_contacts",
        on: ac.activity_id == a.id,
        where: a.account_id == ^account_id,
        select: %{
          id: a.id,
          type: "activity",
          contact_id: ac.contact_id,
          title: a.title,
          occurred_at: a.occurred_at,
          inserted_at: a.inserted_at
        }

    calls_query =
      from c in Call,
        where: c.account_id == ^account_id,
        select: %{
          id: c.id,
          type: "call",
          contact_id: c.contact_id,
          title: fragment("'Call'"),
          occurred_at: c.occurred_at,
          inserted_at: c.inserted_at
        }

    account = Kith.Accounts.get_account!(account_id)

    union_query =
      Enum.reduce(
        [{"activities", activities_query}, {"calls", calls_query}],
        notes_query,
        fn {feature, query}, acc ->
          if OptionalFeatures.enabled?(account, feature),
            do: union_all(acc, ^query),
            else: acc
        end
      )

    from(sub in subquery(union_query),
      order_by: [desc: sub.inserted_at],
      limit: ^limit
    )
    |> Repo.all()
  end

  ## Command Palette

  @doc "Quick search for the command palette — returns up to `limit` contacts with display fields only."
  def search_contacts_for_palette(account_id, query, limit \\ 8) do
    pattern = "%#{String.replace(query, ~r/[%_\\\\]/, "\\\\\\0")}%"

    Contact
    |> where([c], c.account_id == ^account_id)
    |> where([c], is_nil(c.deleted_at))
    |> where(
      [c],
      ilike(c.first_name, ^pattern) or
        ilike(c.last_name, ^pattern) or
        ilike(c.display_name, ^pattern) or
        ilike(c.nickname, ^pattern) or
        ilike(c.company, ^pattern) or
        fragment(
          "EXISTS (SELECT 1 FROM unnest(?) AS alias WHERE alias ILIKE ?)",
          c.aliases,
          ^pattern
        )
    )
    |> order_by([c], asc: c.display_name)
    |> limit(^limit)
    |> select([c], %{id: c.id, display_name: c.display_name, company: c.company})
    |> Repo.all()
  end

  defp touched({:ok, _} = result, account_id, ids) do
    Store.touch(account_id, ids)
    result
  end

  defp touched(result, _account_id, _ids), do: result

  defp tag_contact_ids(tag_id) do
    from(ct in "contact_tags", where: ct.tag_id == ^tag_id, select: ct.contact_id)
  end
end
