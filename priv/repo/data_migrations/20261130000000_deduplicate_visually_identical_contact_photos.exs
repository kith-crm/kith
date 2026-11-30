defmodule Kith.Repo.Migrations.DeduplicateVisuallyIdenticalContactPhotos do
  use Ecto.Migration
  import Ecto.Query

  alias Kith.Contacts.{Contact, Photo, PhotoDeduplication}
  alias Kith.{Repo, Storage}

  require Logger

  # Commit each gallery independently so interrupted upgrades can resume.
  @disable_ddl_transaction true

  def up do
    Logger.info("Starting visual contact photo deduplication")
    {:ok, _} = Application.ensure_all_started(:vix)

    if Application.fetch_env!(:kith, Storage)[:backend] == :s3 do
      {:ok, _} = Application.ensure_all_started(:req)
      {:ok, _} = Application.ensure_all_started(:ex_aws_s3)
    end

    contacts =
      Repo.all(
        from p in Photo,
          group_by: [p.contact_id, p.account_id],
          having: count(p.id) > 1,
          order_by: p.contact_id,
          select: %Contact{id: p.contact_id, account_id: p.account_id}
      )

    count =
      Enum.reduce(contacts, 0, fn contact, count ->
        case PhotoDeduplication.consolidate_gallery(contact) do
          {:ok, pairs} -> count + length(pairs)
          {:error, :not_found} -> count
        end
      end)

    Logger.info(
      "Visual contact photo deduplication scanned #{length(contacts)} galleries and merged #{count} photo rows"
    )
  end

  def down do
    raise "Deduplicated photo rows cannot be restored by rolling back the migration"
  end
end
