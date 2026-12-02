defmodule Kith.Contacts.PhotoStorageTest do
  use Kith.DataCase, async: false

  import Kith.ContactsFixtures
  import Kith.ImportsFixtures

  alias Kith.{Contacts, Imports, Storage}
  alias Kith.Contacts.Write
  alias Vix.Vips.Image

  @moduletag :tmp_dir
  @attrs %{file_name: "source.jpg", content_type: "image/jpeg"}

  setup %{tmp_dir: root} do
    Kith.TestEnv.put_env_restoring(:kith, Storage, backend: :local, path: root)
    on_exit(fn -> File.rm_rf!(root) end)
    user = Kith.AccountsFixtures.user_fixture()
    %{contact: contact_fixture(user.account_id), user: user}
  end

  test "same-size bytes and different contacts each have independent originals", %{
    contact: contact,
    tmp_dir: root
  } do
    other_contact = contact_fixture(contact.account_id)

    assert {:ok, {:created, first}} = Contacts.store_photo(contact, <<1, 2>>, @attrs)
    assert {:ok, {:created, second}} = Contacts.store_photo(contact, <<2, 1>>, @attrs)
    assert {:ok, {:created, third}} = Contacts.store_photo(other_contact, <<1, 2>>, @attrs)
    keys = Enum.sort([first.storage_key, second.storage_key, third.storage_key])
    assert length(Enum.uniq(keys)) == 3

    assert {:ok, {:existing, reused}} =
             Contacts.store_photo(contact, <<1, 2>>, @attrs, check_quota: true)

    assert reused.id == first.id
    assert reused.storage_key == first.storage_key
    assert Path.wildcard(Path.join(root, "*/photos/*")) == Enum.map(keys, &Path.join(root, &1))
  end

  test "reuses re-encoded copies and keeps a similar shot with a changed detail", %{
    contact: contact
  } do
    pixels = example_pixels()

    changed =
      for <<r, g, b <- pixels>>, into: <<>> do
        if r in 75..84 and g in 75..84, do: <<255, 255, 255>>, else: <<r, g, b>>
      end

    original = encode(pixels, ".png")
    copy = encode(pixels, ".png", strip: true, compression: 1)
    assert copy != original

    assert {:ok, {:created, first}} = Contacts.store_photo(contact, original, @attrs)
    assert {:ok, {:existing, reused}} = Contacts.store_photo(contact, copy, @attrs)
    assert reused.id == first.id

    close_copy = encode(close_pixels(pixels), ".png")
    assert {:ok, {:existing, %{id: id}}} = Contacts.store_photo(contact, close_copy, @attrs)
    assert id == first.id

    assert {:ok, {:created, distinct}} =
             Contacts.store_photo(contact, encode(changed, ".png"), @attrs)

    assert distinct.id != first.id
  end

  test "reuses a JPEG with different metadata only on the same contact", %{contact: contact} do
    original = encode(example_pixels(), ".jpg")
    <<255, 216, rest::binary>> = original
    copy = <<255, 216, 255, 254, 0, 6, "copy", rest::binary>>
    other_contact = contact_fixture(contact.account_id)

    assert {:ok, {:created, first}} = Contacts.store_photo(contact, original, @attrs)
    assert {:ok, {:existing, %{id: id}}} = Contacts.store_photo(contact, copy, @attrs)
    assert id == first.id
    assert {:ok, {:created, other}} = Contacts.store_photo(other_contact, copy, @attrs)
    assert other.contact_id == other_contact.id
  end

  test "rollback removes the staged original and preserves an existing object", %{
    contact: contact
  } do
    assert {:ok, {:created, original}} = Contacts.store_photo(contact, <<1, 2>>, @attrs)

    assert {:error, :rollback_probe} =
             Write.transaction(contact.account_id, fn ->
               {:ok, {:created, photo}} = Contacts.store_photo(contact, <<2, 1>>, @attrs)
               send(self(), {:new_storage_key, photo.storage_key})
               Repo.rollback(:rollback_probe)
             end)

    assert_received {:new_storage_key, key}
    assert [stored] = Contacts.list_photos(contact.id)
    assert stored.id == original.id
    assert {:error, :enoent} = Storage.read(key)
    assert {:ok, <<1, 2>>} = Storage.read(original.storage_key)
  end

  test "cleanup previews existing copies and keeps the selected avatar and import link", %{
    contact: contact,
    user: user
  } do
    original = encode(example_pixels(), ".png")
    copy = encode(close_pixels(example_pixels()), ".png")
    duplicate = store_legacy_photo(contact, original, true)
    selected = store_legacy_photo(contact, copy, false)
    {:ok, %{avatar: avatar}} = Contacts.set_avatar(contact, selected)
    import = import_fixture(user.account_id, user.id)

    assert {:ok, _} =
             Imports.record_imported_entity(import, "photo", "source", "photo", duplicate.id)

    proposal = [{duplicate.id, selected.id}]
    assert {:ok, ^proposal} = Contacts.preview_photo_deduplication(contact)
    assert length(Contacts.list_photos(contact.id)) == 2
    assert {:ok, ^proposal} = Contacts.apply_photo_deduplication(contact, proposal)

    assert [%{id: id, is_private: true, avatar_storage_key: ^avatar}] =
             Contacts.list_photos(contact.id)

    assert id == selected.id
    assert Contacts.get_contact!(contact.account_id, contact.id).avatar == avatar
    assert {:ok, ^original} = Storage.read(duplicate.storage_key)
    record = Imports.find_import_record(user.account_id, import.source, "photo", "source")
    assert record.local_entity_id == selected.id
    assert {:ok, []} = Contacts.preview_photo_deduplication(contact)
    assert {:error, :stale_preview} = Contacts.apply_photo_deduplication(contact, proposal)
  end

  test "cleanup checks every duplicate directly against the survivor", %{contact: contact} do
    pixels = example_pixels()
    first = store_legacy_photo(contact, encode(pixels, ".png"), false)
    middle = store_legacy_photo(contact, encode(close_pixels(pixels), ".png"), false)
    last = store_legacy_photo(contact, encode(close_pixels(close_pixels(pixels)), ".png"), false)

    proposal = [{middle.id, first.id}]
    assert {:ok, ^proposal} = Contacts.preview_photo_deduplication(contact)
    assert {:ok, ^proposal} = Contacts.apply_photo_deduplication(contact, proposal)
    assert Enum.sort(Enum.map(Contacts.list_photos(contact.id), & &1.id)) == [first.id, last.id]
  end

  defp store_legacy_photo(contact, bytes, private?) do
    key = Storage.generate_key(contact.account_id, "photos", "source.png")
    {:ok, ^key} = Storage.upload_binary(bytes, key)

    {:ok, photo} =
      Contacts.create_photo(contact, %{
        file_name: "source.png",
        content_type: "image/png",
        file_size: byte_size(bytes),
        storage_key: key,
        is_private: private?
      })

    photo
  end

  defp example_pixels do
    for y <- 0..63, x <- 0..63, into: <<>>, do: <<x * 3, y * 3, 100>>
  end

  defp close_pixels(pixels) do
    # Change one channel by one level in 720 pixels, averaging 0.0586.
    <<head::binary-size(2160), tail::binary>> = pixels
    changed = for <<r, g, b <- head>>, into: <<>>, do: <<r, g, b + 1>>
    changed <> tail
  end

  defp encode(pixels, suffix, opts \\ []) do
    {:ok, image} = Image.new_from_binary(pixels, 64, 64, 3, :VIPS_FORMAT_UCHAR)
    {:ok, bytes} = Image.write_to_buffer(image, suffix, opts)
    bytes
  end
end
