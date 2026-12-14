defmodule ExMailAccounts.Account do
  @moduledoc """
  Ecto schema for `mail_accounts`: non-secret SMTP settings plus a reference to the
  credential in secret_keeper.

  `settings` keys (strings): `"host"`, `"port"` (1..65535), `"ssl"` (boolean, implicit TLS),
  `"tls"` (`"always" | "never" | "if_available"`, STARTTLS) and `"username"`.

  `"tls"` is a request, not a guarantee: without SSL, a host that is not a loopback
  address (`127.0.0.0/8`, `::1`, `localhost`) is always dialled with STARTTLS required,
  so the password is never sent in plain text to a remote server. `"never"` and
  `"if_available"` take effect only on loopback. Changing `"host"` (trimmed,
  case-insensitive) through `ExMailAccounts.update_account/3` clears the stored password;
  other settings changes keep it.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "mail_accounts" do
    field(:owner_type, :string)
    field(:owner_id, :string)
    field(:name, :string, default: "default")
    field(:email_address, :string)
    field(:display_name, :string)
    field(:provider, :string, default: "smtp")
    field(:settings, :map, default: %{})
    field(:credential_ref, Ecto.UUID)
    field(:send_mode, :string, default: "sandbox")
    field(:is_default, :boolean, default: false)
    field(:is_active, :boolean, default: true)
    field(:last_test_at, :utc_datetime_usec)
    field(:last_test_status, :string)
    field(:last_error, :string)
    timestamps()
  end

  @type t :: %__MODULE__{}

  @cast [
    :name,
    :email_address,
    :display_name,
    :provider,
    :settings,
    :send_mode,
    :is_default,
    :is_active
  ]
  @text [:name, :email_address, :display_name, :owner_type, :owner_id]
  # Dot-atom local part (no leading, trailing or consecutive dots); domain labels of
  # letters, digits and hyphens, no leading or trailing hyphen, at least one dot.
  @atext "[A-Za-z0-9!#$%&'*+\\/=?^_`{|}~-]+"
  @label "[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?"
  @email Regex.compile!("\\A#{@atext}(?:\\.#{@atext})*@#{@label}(?:\\.#{@label})+\\z")
  @control ~r/[\x00-\x1f\x7f\x{85}\x{2028}\x{2029}]/u
  @settings_keys ~w(host port ssl tls username)
  @tls ~w(always never if_available)

  @doc """
  Changeset for the caller-editable fields. Owner is set by the context, not cast.

  It does not clear the stored password or the last test result when connection settings
  change; that happens only in `ExMailAccounts.update_account/3`, which hosts must use to
  edit accounts. Writing this changeset directly through a repo skips those resets.
  """
  def changeset(%__MODULE__{} = account, attrs) do
    account
    |> cast(attrs, @cast, empty_values: [])
    |> update_change(:display_name, &blank_to_nil/1)
    |> validate_required([
      :email_address,
      :name,
      :provider,
      :settings,
      :send_mode,
      :is_default,
      :is_active
    ])
    |> validate_change(:email_address, fn _, v ->
      if valid_email?(v), do: [], else: [email_address: "has invalid format"]
    end)
    |> validate_length(:display_name, max: 128)
    |> validate_length(:name, min: 1, max: 128)
    |> validate_inclusion(:provider, ~w(smtp graph))
    |> validate_inclusion(:send_mode, ~w(sandbox real))
    |> validate_text(@text)
    |> validate_no_newlines([:email_address, :name])
    |> validate_no_control([:display_name])
    |> update_change(:settings, &stringify_keys/1)
    |> validate_settings()
    |> validate_owner()
    |> unique_constraint(:name,
      name: :mail_accounts_owner_type_owner_id_name_index,
      message: "has already been taken"
    )
    |> default_constraint()
  end

  @doc false
  def default_constraint(changeset) do
    unique_constraint(changeset, :is_default,
      name: :mail_accounts_one_default_per_owner_index,
      message: "default already set"
    )
  end

  @doc false
  # The one address rule: account email_address, recipients and Reply-To. ASCII only, at
  # most 254 bytes.
  @spec valid_email?(term) :: boolean
  def valid_email?(v) when is_binary(v),
    do: byte_size(v) <= 254 and Regex.match?(@email, v)

  def valid_email?(_), do: false

  @doc "Sets the owner on a new account."
  def put_owner(%__MODULE__{} = account, {type, id}) do
    %{account | owner_type: type, owner_id: id}
  end

  defp validate_owner(changeset) do
    type = get_field(changeset, :owner_type)
    id = get_field(changeset, :owner_id)

    cond do
      is_nil(type) and is_nil(id) ->
        changeset

      is_binary(type) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, type) and is_binary(id) and
          id != "" ->
        changeset

      true ->
        add_error(changeset, :owner_type, "invalid owner")
    end
  end

  defp validate_text(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, cs ->
      validate_change(cs, field, fn _, v ->
        if clean_text?(v), do: [], else: [{field, "must be valid text without NUL"}]
      end)
    end)
  end

  defp validate_no_newlines(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, cs ->
      validate_change(cs, field, fn _, v ->
        if is_binary(v) and String.match?(v, ~r/[\r\n]/),
          do: [{field, "must not contain line breaks"}],
          else: []
      end)
    end)
  end

  defp validate_no_control(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, cs ->
      validate_change(cs, field, fn _, v ->
        if is_binary(v) and String.valid?(v) and String.match?(v, @control),
          do: [{field, "must not contain control characters"}],
          else: []
      end)
    end)
  end

  @doc "Internal: sets or clears the credential reference (not part of the public cast)."
  def credential_changeset(%__MODULE__{} = account, ref) when is_binary(ref) or is_nil(ref) do
    change(account, credential_ref: ref)
  end

  @doc "Internal: records a connection test result (not part of the public cast)."
  def test_result_changeset(%__MODULE__{} = account, status, error)
      when status in ["ok", "failed"] and (is_binary(error) or is_nil(error)) do
    change(account,
      last_test_at: DateTime.utc_now(),
      last_test_status: status,
      last_error: error
    )
  end

  defp blank_to_nil(v) when is_binary(v) do
    if String.valid?(v) and String.trim(v) == "", do: nil, else: v
  end

  defp blank_to_nil(v), do: v

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      kv -> kv
    end)
  end

  defp stringify_keys(other), do: other

  defp validate_settings(changeset) do
    validate_change(changeset, :settings, fn _, settings ->
      if is_map(settings) and Enum.all?(settings, &valid_setting?/1),
        do: [],
        else: [settings: "has invalid or unsupported keys"]
    end)
  end

  defp valid_setting?({"host", v}),
    do:
      is_binary(v) and clean_text?(v) and v != "" and byte_size(v) <= 255 and
        not String.match?(v, ~r/[\r\n\s]/)

  defp valid_setting?({"username", v}),
    do:
      is_binary(v) and clean_text?(v) and byte_size(v) <= 254 and not String.match?(v, ~r/[\r\n]/)

  defp valid_setting?({"port", v}), do: is_integer(v) and v in 1..65_535
  defp valid_setting?({"ssl", v}), do: is_boolean(v)
  defp valid_setting?({"tls", v}), do: v in @tls
  defp valid_setting?({k, _}) when k in @settings_keys, do: false
  defp valid_setting?(_), do: false

  @doc false
  def clean_text?(v) when is_binary(v), do: String.valid?(v) and not String.contains?(v, <<0>>)
  def clean_text?(_), do: true
end
