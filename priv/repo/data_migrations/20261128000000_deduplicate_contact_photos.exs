defmodule Kith.Repo.Migrations.DeduplicateContactPhotos do
  use Ecto.Migration
  import Ecto.Query

  alias Kith.Contacts.{Avatar, Contact, Photo, Write}
  alias Kith.Imports.ImportRecord
  alias Kith.Repo
  alias Kith.Storage

  require Logger

  # Keep each contact's commit independent of the migration transaction.
  @disable_ddl_transaction true

  def up do
    if Application.fetch_env!(:kith, Storage)[:backend] == :s3 do
      {:ok, _} = Application.ensure_all_started(:req)
      {:ok, _} = Application.ensure_all_started(:ex_aws_s3)
    end

    from(p in Photo,
      group_by: [p.contact_id, p.account_id],
      having: count(p.id) > 1,
      order_by: p.contact_id,
      select: {p.contact_id, p.account_id}
    )
    |> Repo.all()
    |> Enum.each(fn {contact_id, account_id} ->
      {:ok, _} = Write.transaction(account_id, fn -> deduplicate(contact_id, account_id) end)
    end)
  end

  def down do
    raise "Deduplicated photo rows cannot be restored by rolling back the migration"
  end

  defp deduplicate(contact_id, account_id) do
    originals =
      from p in Photo, where: p.contact_id == ^contact_id and p.account_id == ^account_id

    if contact = Repo.get_by(Contact, id: contact_id, account_id: account_id) do
      originals
      |> Repo.all()
      |> Enum.reject(&Photo.pending_sync?/1)
      |> Enum.group_by(&hash_original/1, & &1.id)
      |> Enum.each(fn
        {nil, _} -> :ok
        {_hash, [_]} -> :ok
        group -> consolidate(contact, originals, group)
      end)
    end
  end

  defp hash_original(photo) do
    case Storage.read(photo.storage_key) do
      {:ok, bytes} ->
        Avatar.hash(bytes)

      {:error, reason} when reason in [:not_found, :enoent] ->
        missing_photo(photo)

      {:error, {:http_error, 404, _}} ->
        missing_photo(photo)

      {:error, reason} ->
        raise "Could not read original for photo #{photo.id}: #{inspect(reason)}"
    end
  end

  defp missing_photo(photo) do
    Logger.warning("Skipping photo #{photo.id} because its original is missing")
    nil
  end

  defp consolidate(contact, originals, {hash, ids}) do
    matching = from p in originals, where: p.id in ^ids

    survivor = matching |> order_for_survivor(contact.avatar) |> limit(1) |> Repo.one!()

    duplicates = from p in matching, where: p.id != ^survivor.id
    duplicate_ids = from p in duplicates, select: p.id
    private? = Repo.exists?(from p in matching, where: p.is_private)

    Repo.update_all(
      from(r in ImportRecord,
        where:
          r.account_id == ^contact.account_id and r.local_entity_type == "photo" and
            r.local_entity_id in subquery(duplicate_ids)
      ),
      set: [local_entity_id: survivor.id]
    )

    # Keep the storage objects so existing links and other references stay valid.
    Repo.delete_all(duplicates)

    hash_owner? =
      Repo.exists?(from p in originals, where: p.id != ^survivor.id and p.content_hash == ^hash)

    survivor
    |> Ecto.Changeset.change(
      content_hash: if(hash_owner?, do: survivor.content_hash, else: hash),
      is_private: private?
    )
    |> Repo.update!()
  end

  defp order_for_survivor(query, nil), do: order_by(query, [p], asc: p.id)

  defp order_for_survivor(query, avatar) do
    order_by(query, [p],
      desc_nulls_last: p.storage_key == ^avatar or p.avatar_storage_key == ^avatar,
      asc: p.id
    )
  end
end
