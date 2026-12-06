defmodule ExMailAccounts.Delivery do
  @moduledoc "Ecto schema for `mail_deliveries`: one row per `deliver/3` attempt."
  use Ecto.Schema

  schema "mail_deliveries" do
    field(:account_id, Ecto.UUID)
    field(:owner_type, :string)
    field(:owner_id, :string)
    field(:mode, :string)
    field(:status, :string)
    field(:reason, :string)
    field(:context, :string)
    field(:recipient_count, :integer, default: 0)
    field(:subject, :string)
    field(:to, {:array, :string})
    field(:cc, {:array, :string})
    field(:bcc, {:array, :string})
    field(:reply_to, :string)
    field(:html_body, :string)
    field(:text_body, :string)
    field(:inserted_at, :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
