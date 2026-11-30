defmodule Kith.Contacts.PhotoDeduplication do
  @moduledoc false

  import Ecto.Query

  alias Kith.Contacts.{Avatar, Contact, Photo, Write}
  alias Kith.Imports.ImportRecord
  alias Kith.{Repo, Storage}
  alias Vix.Vips.{Image, Operation}

  @size 64
  @channels @size * @size * 3
  # The production copies scored up to 0.06 after rounding to two decimals.
  @difference_budget div(@channels * 65, 1000)
  @max_source_bytes 10_000_000
  @max_pixels 40_000_000

  def fingerprint(bytes) when byte_size(bytes) <= @max_source_bytes do
    with true <- supported?(bytes),
         {:ok, source} <- Image.new_from_buffer(bytes),
         {width, height, _} <- Image.shape(source),
         true <- width > 0 and height > 0 and width * height <= @max_pixels,
         false <- multi_page?(source),
         {:ok, thumb} <-
           Operation.thumbnail_buffer(bytes, @size, height: @size, size: :VIPS_SIZE_FORCE),
         {:ok, rgb} <- Operation.colourspace(thumb, :VIPS_INTERPRETATION_sRGB),
         {@size, @size, 3} <- Image.shape(rgb),
         {:ok, pixels} <- Image.write_to_binary(rgb),
         true <- byte_size(pixels) == @channels do
      {aspect_ratio(source, width, height), pixels}
    else
      _ -> nil
    end
  end

  def fingerprint(_bytes), do: nil

  def stored_fingerprint(photo), do: stored_fingerprint(photo, :best_effort)

  defp stored_fingerprint(%Photo{file_size: size} = photo, mode)
       when size <= @max_source_bytes do
    unless Photo.pending_sync?(photo) do
      case Storage.read(photo.storage_key) do
        {:ok, bytes} -> fingerprint(bytes)
        {:error, reason} -> handle_read_error(photo, reason, mode)
      end
    end
  end

  defp stored_fingerprint(_photo, _mode), do: nil

  defp handle_read_error(_photo, _reason, :best_effort), do: nil
  defp handle_read_error(_photo, reason, :strict) when reason in [:enoent, :not_found], do: nil
  defp handle_read_error(_photo, {:http_error, 404, _}, :strict), do: nil

  defp handle_read_error(photo, _reason, :strict) do
    raise "Could not read original for visual deduplication of photo #{photo.id}"
  end

  def matches?({aspect_a, a}, {aspect_b, b}) do
    abs(aspect_a - aspect_b) <= min(aspect_a, aspect_b) * 0.01 and
      within_budget?(a, b, @difference_budget)
  end

  def matches?(_a, _b), do: false

  def preview(%Contact{} = contact), do: run(contact, :preview)

  def apply_preview(%Contact{} = contact, proposal) when is_list(proposal),
    do: run(contact, {:apply, proposal})

  def consolidate_gallery(%Contact{} = contact), do: run(contact, :migrate)

  defp run(contact, mode) do
    Write.transaction(contact.account_id, fn ->
      current = Repo.get_by(Contact, id: contact.id, account_id: contact.account_id)
      if is_nil(current), do: Repo.rollback(:not_found)

      read_mode = if mode == :migrate, do: :strict, else: :best_effort
      pairs = duplicate_pairs(current, read_mode)
      proposal = Enum.map(pairs, fn {duplicate, survivor} -> {duplicate.id, survivor.id} end)

      finish(mode, proposal, pairs, current.account_id)
      proposal
    end)
  end

  defp finish(:preview, _proposal, _pairs, _account_id), do: :ok

  defp finish(:migrate, _proposal, pairs, account_id), do: consolidate_pairs(pairs, account_id)

  defp finish({:apply, proposal}, proposal, pairs, account_id),
    do: consolidate_pairs(pairs, account_id)

  defp finish({:apply, _stale}, _proposal, _pairs, _account_id),
    do: Repo.rollback(:stale_preview)

  defp consolidate_pairs(pairs, account_id) do
    Enum.each(pairs, fn {duplicate, survivor} -> consolidate(duplicate, survivor) end)
    if pairs != [], do: Storage.bust_usage_cache(account_id)
  end

  defp duplicate_pairs(contact, read_mode) do
    photos =
      Repo.all(
        from p in Photo,
          where: p.contact_id == ^contact.id and p.account_id == ^contact.account_id,
          order_by: p.id
      )
      |> Enum.sort_by(fn photo -> not Avatar.selected?(contact, photo) end)

    fingerprints =
      for photo <- photos,
          fingerprint = stored_fingerprint(photo, read_mode),
          do: {photo, fingerprint}

    {_survivors, pairs} = Enum.reduce(fingerprints, {[], []}, &pair_with_survivor/2)
    Enum.reverse(pairs)
  end

  defp pair_with_survivor({photo, fingerprint} = candidate, {survivors, pairs}) do
    case Enum.find(survivors, fn {_photo, other} -> matches?(fingerprint, other) end) do
      {survivor, _} -> {survivors, [{photo, survivor} | pairs]}
      nil -> {survivors ++ [candidate], pairs}
    end
  end

  defp consolidate(duplicate, survivor) do
    Repo.update_all(
      from(r in ImportRecord,
        where:
          r.account_id == ^duplicate.account_id and r.local_entity_type == "photo" and
            r.local_entity_id == ^duplicate.id
      ),
      set: [local_entity_id: survivor.id]
    )

    if duplicate.is_private do
      survivor |> Ecto.Changeset.change(is_private: true) |> Repo.update!()
    end

    Repo.delete!(duplicate)
  end

  defp supported?(<<0xFF, 0xD8, 0xFF, _::binary>>), do: true
  defp supported?(<<137, "PNG", 13, 10, 26, 10, _::binary>>), do: true
  defp supported?(_bytes), do: false

  defp multi_page?(source) do
    case Image.header_value(source, "n-pages") do
      {:ok, pages} -> pages > 1
      _ -> false
    end
  end

  defp aspect_ratio(source, width, height) do
    case Image.header_value(source, "orientation") do
      {:ok, orientation} when orientation in 5..8 -> height / width
      _ -> width / height
    end
  end

  defp within_budget?(_a, _b, remaining) when remaining < 0, do: false
  defp within_budget?(<<>>, <<>>, _remaining), do: true

  defp within_budget?(<<a, rest_a::binary>>, <<b, rest_b::binary>>, remaining),
    do: within_budget?(rest_a, rest_b, remaining - abs(a - b))
end
