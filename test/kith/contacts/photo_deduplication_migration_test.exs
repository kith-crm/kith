defmodule Kith.Contacts.PhotoDeduplicationMigrationTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  import Kith.AccountsFixtures
  import Kith.ContactsFixtures
  import Kith.ImportsFixtures

  alias Kith.{AvatarFixtures, Contacts, Imports, Repo, Storage}
  alias Kith.Contacts.{Avatar, Photo}
  alias Kith.Repo.Migrations.DeduplicateContactPhotos
  alias Kith.Storage.Local

  Code.require_file("priv/repo/data_migrations/20261128000000_deduplicate_contact_photos.exs")

  @moduletag :tmp_dir
  @version 20_261_128_000_000
  @visual_version 20_261_130_000_000

  setup %{tmp_dir: root} do
    on_exit(fn -> File.rm_rf!(root) end)

    Kith.TestEnv.put_env_restoring(
      :kith,
      Repo,
      Keyword.put(Repo.config(), :migration_source, "photo_dedup_test_migrations")
    )

    # Run the release migrator outside the test sandbox.
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        pool: DBConnection.ConnectionPool,
        pool_size: 3
      )

    previous_repo = Repo.put_dynamic_repo(repo)
    account_id = user_fixture().account_id
    Kith.TestEnv.put_env_restoring(:kith, Storage, backend: :local, path: root)

    on_exit(fn ->
      Repo.put_dynamic_repo(repo)
      Repo.delete_all(from a in Kith.Accounts.Account, where: a.id == ^account_id)
      Repo.query!("DROP TABLE IF EXISTS photo_dedup_test_migrations")
      Repo.put_dynamic_repo(previous_repo)
      Supervisor.stop(repo)
    end)

    # Keep the pool alive for the cleanup callback after the test process exits.
    Process.unlink(repo)
    %{account_id: account_id}
  end

  test "a database that ran the byte-hash migration applies the visual migration once", %{
    account_id: account_id
  } do
    contact = contact_fixture(account_id)
    {first, original} = AvatarFixtures.stored_photo(contact, suffix: ".jpg")
    <<255, 216, rest::binary>> = original
    copy = <<255, 216, 255, 254, 0, 6, "copy", rest::binary>>
    selected = store_photo(contact, copy)
    {:ok, %{avatar: avatar}} = Contacts.set_avatar(contact, selected)

    assert :ok = migrate()
    assert length(Contacts.list_photos(contact.id)) == 2

    mark_legacy_identities_migration_applied()
    assert visual_migrate() == [@visual_version]
    assert visual_migrate() == []

    assert [%{id: survivor, avatar_storage_key: ^avatar}] = Contacts.list_photos(contact.id)
    assert survivor == selected.id
    assert {:ok, ^original} = Storage.read(first.storage_key)
  end

  test "the visual migration retries unreadable storage after committing earlier galleries", %{
    account_id: account_id
  } do
    first = contact_fixture(account_id)
    second = contact_fixture(account_id)
    {first_survivor, original} = AvatarFixtures.stored_photo(first, suffix: ".jpg")
    {second_survivor, ^original} = AvatarFixtures.stored_photo(second, suffix: ".jpg")
    <<255, 216, rest::binary>> = original
    copy = <<255, 216, 255, 254, 0, 6, "copy", rest::binary>>
    store_photo(first, copy)
    second_duplicate = store_photo(second, copy)

    assert :ok = migrate()
    mark_legacy_identities_migration_applied()

    key = second_duplicate.storage_key
    path = Local.full_path(key)
    File.rm!(path)
    File.ln_s!("missing-target", path)

    assert_raise RuntimeError,
                 ~r/Could not read original for visual deduplication/,
                 &visual_migrate/0

    assert [%{id: id}] = Contacts.list_photos(first.id)
    assert id == first_survivor.id
    assert length(Contacts.list_photos(second.id)) == 2

    File.rm!(path)
    assert {:ok, ^key} = Storage.upload_binary(copy, key)
    assert visual_migrate() == [@visual_version]
    assert [%{id: id}] = Contacts.list_photos(second.id)
    assert id == second_survivor.id
  end

  test "the release migrator consolidates duplicates among distinct photos", %{
    account_id: account_id
  } do
    contact = contact_fixture(account_id)
    other = contact_fixture(account_id)
    user = Repo.get_by!(Kith.Accounts.User, account_id: account_id)
    import_job = import_fixture(account_id, user.id)

    {duplicate, bytes} = AvatarFixtures.stored_photo(contact)
    for n <- 1..70, do: store_photo(contact, <<n>>)
    {selected, ^bytes} = AvatarFixtures.stored_photo(contact)
    {independent, ^bytes} = AvatarFixtures.stored_photo(other)
    {different, _} = AvatarFixtures.stored_photo(contact, color: [20, 40, 180])

    duplicate
    |> Ecto.Changeset.change(content_hash: Avatar.hash(bytes), is_private: true)
    |> Repo.update!()

    assert {:ok, _} =
             Imports.record_imported_entity(
               import_job,
               "photo",
               "original",
               "photo",
               duplicate.id
             )

    assert {:ok, %{avatar: avatar}} = Contacts.set_avatar(contact, selected)

    assert :ok = migrate()
    assert :already_up = migrate()

    photos = Map.new(Contacts.list_photos(contact.id), &{&1.id, &1})
    assert map_size(photos) == 72
    refute Map.has_key?(photos, duplicate.id)
    assert Map.has_key?(photos, different.id)
    assert photos[selected.id].avatar_storage_key == avatar
    assert photos[selected.id].storage_key == selected.storage_key
    assert photos[selected.id].content_hash == Avatar.hash(bytes)
    assert photos[selected.id].is_private
    assert Contacts.get_contact!(user.account_id, contact.id).avatar == avatar
    assert [^independent] = Contacts.list_photos(other.id)
    assert {:ok, ^bytes} = Storage.read(duplicate.storage_key)

    record = Imports.find_import_record(user.account_id, import_job.source, "photo", "original")
    assert record.local_entity_id == selected.id
  end

  test "deduplicates every candidate contact", %{account_id: account_id} do
    survivors =
      for _ <- 1..65 do
        contact = contact_fixture(account_id)
        survivor = store_photo(contact, "same")
        store_photo(contact, "same")
        survivor
      end

    assert :ok = migrate()

    for survivor <- survivors do
      assert [%{id: id}] = Contacts.list_photos(survivor.contact_id)
      assert id == survivor.id
    end
  end

  test "a storage error preserves earlier commits and the migration can be retried", %{
    account_id: account_id
  } do
    first = contact_fixture(account_id)
    second = contact_fixture(account_id)
    first_survivor = store_photo(first, "first")
    first_duplicate = store_photo(first, "first")
    second_survivor = store_photo(second, "second")
    second_duplicate = store_photo(second, "second")

    # A symlink produces a read error distinct from a missing file.
    key = second_duplicate.storage_key
    path = Local.full_path(key)
    File.rm!(path)
    File.ln_s!("missing-target", path)

    assert_raise RuntimeError, ~r/Could not read original/, &migrate/0
    assert [%{id: id}] = Contacts.list_photos(first.id)
    assert id == first_survivor.id
    assert {:ok, "first"} = Storage.read(first_duplicate.storage_key)
    assert length(Contacts.list_photos(second.id)) == 2

    File.rm!(path)
    assert {:ok, ^key} = Storage.upload_binary("second", key)
    assert :ok = migrate()
    assert [%{id: id}] = Contacts.list_photos(second.id)
    assert id == second_survivor.id
  end

  test "missing and pending originals are left alone", %{account_id: account_id} do
    contact = contact_fixture(account_id)
    survivor = store_photo(contact, "same")
    duplicate = store_photo(contact, "same")
    missing = store_photo(contact, "same")
    :ok = Storage.delete(missing.storage_key)

    pending =
      store_photo(contact, "same")
      |> Ecto.Changeset.change(storage_key: "pending_sync:123")
      |> Repo.update!()

    assert :ok = migrate()

    ids = contact.id |> Contacts.list_photos() |> Enum.map(& &1.id)
    assert Enum.sort(ids) == Enum.sort([survivor.id, missing.id, pending.id])
    assert {:ok, "same"} = Storage.read(duplicate.storage_key)
  end

  test "uses current photos and avatar when a candidate contact changes", %{
    account_id: account_id
  } do
    contact = contact_fixture(account_id)
    first = store_photo(contact, "same")
    {second, bytes} = AvatarFixtures.stored_photo(contact)
    {third, ^bytes} = AvatarFixtures.stored_photo(contact)
    {:ok, _} = Contacts.set_avatar(contact, second)

    parent = self()
    repo = Repo.get_dynamic_repo()
    once = :atomics.new(1, [])
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:kith, :repo, :query], &__MODULE__.after_scan/4, %{
        once: once,
        parent: parent,
        repo: repo,
        contact: contact,
        second: second,
        third: third,
        bytes: bytes
      })

    on_exit(fn -> :telemetry.detach(handler) end)

    assert :ok = DeduplicateContactPhotos.up()
    assert_received {:changed, avatar}
    survivors = Map.new(Contacts.list_photos(contact.id), &{&1.id, &1})
    assert Enum.sort(Map.keys(survivors)) == Enum.sort([first.id, third.id])
    assert survivors[third.id].avatar_storage_key == avatar
    assert Contacts.get_contact!(account_id, contact.id).avatar == avatar
  end

  def after_scan(_event, _measurements, %{query: query}, context) do
    if is_binary(query) and String.contains?(query, "HAVING") and
         :atomics.compare_exchange(context.once, 1, 0, 1) == :ok do
      Task.async(fn ->
        Repo.put_dynamic_repo(context.repo)
        # Change both the photo snapshot and the selected avatar from another connection.
        {:ok, contact} = Contacts.set_avatar(context.contact, context.third)
        {:ok, _} = Contacts.delete_photo(context.second)
        store_photo(context.contact, context.bytes)
        send(context.parent, {:changed, contact.avatar})
      end)
      |> Task.await(5_000)
    end
  end

  def after_scan(_event, _measurements, _metadata, _context), do: :ok

  defp visual_migrate do
    Ecto.Migrator.run(Repo, "priv/repo/data_migrations", :up, to: @visual_version, log: false)
  end

  defp mark_legacy_identities_migration_applied do
    Repo.query!(
      "INSERT INTO photo_dedup_test_migrations (version, inserted_at) VALUES ($1, now())",
      [
        20_261_127_000_001
      ]
    )
  end

  defp migrate do
    Ecto.Migrator.up(Repo, @version, DeduplicateContactPhotos, log: false)
  end

  defp store_photo(contact, bytes) do
    key = Storage.generate_key(contact.account_id, "photos", "photo.jpg")
    {:ok, ^key} = Storage.upload_binary(bytes, key)

    {:ok, %Photo{} = photo} =
      Contacts.create_photo(contact, %{
        storage_key: key,
        file_name: "photo.jpg",
        file_size: byte_size(bytes),
        content_type: "image/jpeg"
      })

    photo
  end
end
