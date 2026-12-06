defmodule ExMailAccounts.Migration do
  @moduledoc """
  Creates (`up/1`) or drops (`down/1`) the `mail_accounts` and `mail_deliveries` tables.
  Call from a host migration. Safe to run more than once. `opts[:prefix]` is passed to every statement.
  """
  use Ecto.Migration

  def up(opts \\ []) do
    prefix = validate_prefix!(opts[:prefix])

    create_if_not_exists table(:mail_accounts, primary_key: false, prefix: prefix) do
      add(:id, :uuid, primary_key: true)
      add(:owner_type, :text, null: false)
      add(:owner_id, :text, null: false)
      add(:name, :text, null: false)
      add(:email_address, :text, null: false)
      add(:display_name, :text)
      add(:provider, :text, null: false, default: "smtp")
      add(:settings, :map, null: false, default: %{})
      add(:credential_ref, :uuid)
      add(:send_mode, :text, null: false, default: "sandbox")
      add(:is_default, :boolean, null: false, default: false)
      add(:is_active, :boolean, null: false, default: true)
      add(:last_test_at, :utc_datetime_usec)
      add(:last_test_status, :text)
      add(:last_error, :text)
      timestamps(type: :utc_datetime_usec)
    end

    add_check(
      prefix,
      "mail_accounts",
      "mail_accounts_provider_check",
      "provider IN ('smtp','graph')"
    )

    add_check(
      prefix,
      "mail_accounts",
      "mail_accounts_send_mode_check",
      "send_mode IN ('sandbox','real')"
    )

    add_check(
      prefix,
      "mail_accounts",
      "mail_accounts_last_test_status_check",
      "last_test_status IS NULL OR last_test_status IN ('ok','failed')"
    )

    create_if_not_exists(
      unique_index(:mail_accounts, [:owner_type, :owner_id, :name], prefix: prefix)
    )

    create_if_not_exists(
      unique_index(:mail_accounts, [:owner_type, :owner_id],
        where: "is_default",
        name: :mail_accounts_one_default_per_owner_index,
        prefix: prefix
      )
    )

    create_if_not_exists table(:mail_deliveries, prefix: prefix) do
      add(:account_id, :uuid)
      add(:owner_type, :text)
      add(:owner_id, :text)
      add(:mode, :text, null: false)
      add(:status, :text, null: false)
      add(:reason, :text)
      add(:context, :text)
      add(:recipient_count, :integer, null: false, default: 0)
      add(:subject, :text)
      add(:to, {:array, :text})
      add(:cc, {:array, :text})
      add(:bcc, {:array, :text})
      add(:reply_to, :text)
      add(:html_body, :text)
      add(:text_body, :text)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    add_check(
      prefix,
      "mail_deliveries",
      "mail_deliveries_mode_check",
      "mode IN ('real','sandbox')"
    )

    add_check(
      prefix,
      "mail_deliveries",
      "mail_deliveries_status_check",
      "status IN ('sent','captured','failed','refused')"
    )

    create_if_not_exists(
      index(:mail_deliveries, [:owner_type, :owner_id, :inserted_at], prefix: prefix)
    )

    create_if_not_exists(index(:mail_deliveries, [:account_id], prefix: prefix))
  end

  def down(opts \\ []) do
    prefix = validate_prefix!(opts[:prefix])
    drop_if_exists(table(:mail_deliveries, prefix: prefix))
    drop_if_exists(table(:mail_accounts, prefix: prefix))
  end

  defp add_check(prefix, table, name, expr) do
    regclass = if prefix, do: ~s("#{prefix}"."#{table}"), else: table

    execute("""
    DO $$ BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = '#{name}' AND conrelid = to_regclass('#{regclass}')
      ) THEN
        ALTER TABLE #{regclass} ADD CONSTRAINT #{name} CHECK (#{expr});
      END IF;
    END $$;
    """)
  end

  defp validate_prefix!(nil), do: nil

  defp validate_prefix!(prefix) do
    if is_binary(prefix) and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, prefix) do
      prefix
    else
      raise ArgumentError, "invalid ex_mail_accounts migration prefix"
    end
  end
end
