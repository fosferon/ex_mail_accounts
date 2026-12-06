defmodule ExMailAccounts.Deliver do
  @moduledoc false
  # The single send path behind ExMailAccounts.deliver/3. See its doc for the contract.

  require Logger

  alias ExMailAccounts.{Account, Capability, Delivery, Resolver, SMTP}

  @name_max 128
  @context_max 255
  # Runs of line breaks and tabs (including the Unicode line separators) become one space.
  @fold ~r/[\r\n\t\x{85}\x{2028}\x{2029}]+/u
  @control ~r/[\p{Cc}\x{2028}\x{2029}]/u
  @header_name ~r/\A[!-9;-~]{1,76}\z/
  @allowed_headers ~w(in-reply-to references message-id auto-submitted precedence)

  @spec deliver(term, term, term) :: {:ok, :sent | :captured} | {:error, atom}
  def deliver(email, scope, opts) do
    with true <- is_list(opts) and Keyword.keyword?(opts),
         {:ok, repo, rp} <- ExMailAccounts.repo_config(opts) do
      :telemetry.span([:ex_mail_accounts, :deliver], meta(nil, nil, nil, nil), fn ->
        {result, meta} = run(email, scope, opts, repo, rp)
        {result, meta}
      end)
    else
      _ -> {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  catch
    _, _ -> {:error, :invalid}
  end

  defp run(email, scope, opts, repo, rp) do
    account = resolve(scope, opts)
    owner = owner_of(account, scope)
    ctx = %{repo: repo, rp: rp, opts: opts, account: account, owner: owner}

    cond do
      not is_struct(email, Swoosh.Email) ->
        refuse(ctx, :invalid, "invalid message")

      is_nil(account) ->
        refuse(ctx, :no_account, "no_account")

      true ->
        case prepare(email, account) do
          {:ok, email} -> check(ctx, email)
          :error -> refuse(ctx, :invalid, "invalid message")
        end
    end
  rescue
    _ -> {{:error, :invalid}, meta(nil, nil, nil, :refused)}
  catch
    _, _ -> {{:error, :invalid}, meta(nil, nil, nil, :refused)}
  end

  # capability/2 is the single source of the mode; deliver never computes it itself.
  defp check(ctx, email) do
    case Capability.capability(ctx.account, ctx.opts) do
      {:real_capable, _} -> send_real(ctx, email)
      {:sandbox_capable, _} -> capture(ctx, email)
      {:inoperable, cause} -> refuse(ctx, inoperable_error(cause), cause_text(cause))
      _ -> refuse(ctx, :invalid, "invalid")
    end
  end

  defp capture(ctx, email) do
    record(ctx, :sandbox, :captured, nil, %{
      subject: email.subject,
      recipient_count: recipient_count(email),
      to: addresses(email.to),
      cc: addresses(email.cc),
      bcc: addresses(email.bcc),
      reply_to: reply_to_text(email.reply_to),
      html_body: email.html_body,
      text_body: email.text_body
    })

    {{:ok, :captured}, meta(ctx, :sandbox, :captured)}
  end

  defp send_real(ctx, email) do
    content = %{subject: email.subject, recipient_count: recipient_count(email)}

    case ExMailAccounts.fetch_password(ctx.account, ctx.opts) do
      {:ok, password} ->
        result =
          with {:ok, options} <- SMTP.adapter_options(ctx.account, password),
               do: SMTP.deliver(email, options)

        case result do
          :ok ->
            record(ctx, :real, :sent, nil, content)
            {{:ok, :sent}, meta(ctx, :real, :sent)}

          {:error, text} ->
            record(ctx, :real, :failed, safe_text(text), content)
            {{:error, :delivery_failed}, meta(ctx, :real, :failed)}
        end

      {:error, reason} when reason in [:no_credential, :key_unavailable, :decryption_failed] ->
        refuse(ctx, reason, Atom.to_string(reason), :real)

      _ ->
        refuse(ctx, :no_credential, "no_credential", :real)
    end
  end

  # Refused rows record :sandbox, except a refusal on the real path (after capability said
  # real-capable), which records :real.
  defp refuse(ctx, error, reason_text, mode \\ :sandbox) do
    if ctx.account || ctx.owner, do: record(ctx, mode, :refused, reason_text, %{})
    {{:error, error}, meta(ctx, mode, :refused)}
  end

  # capability/2 causes mapped to deliver/3 errors.
  defp inoperable_error(:inactive), do: :inactive

  defp inoperable_error(:not_found), do: :no_account
  defp inoperable_error(_), do: :invalid

  defp cause_text(cause) when is_atom(cause) and not is_nil(cause), do: Atom.to_string(cause)
  defp cause_text(_), do: "inoperable"

  # Only the redaction module's fixed texts reach here; the guard is a second line.
  defp safe_text(text) when is_binary(text), do: String.slice(text, 0, 500)
  defp safe_text(_), do: "delivery failed"

  ## Resolution

  defp resolve(scope, opts) do
    resolver =
      Keyword.get(opts, :resolver) ||
        Application.get_env(:ex_mail_accounts, :resolver, Resolver.Default)

    if is_atom(resolver) and Code.ensure_loaded?(resolver) and
         function_exported?(resolver, :resolve, 2) do
      case resolver.resolve(scope, opts) do
        {:ok, %Account{id: id} = account} when is_binary(id) -> account
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp owner_of(%Account{owner_type: type, owner_id: id}, _scope), do: {type, id}

  defp owner_of(nil, scope) do
    case ExMailAccounts.normalize_owner(scope) do
      {:ok, owner} -> owner
      _ -> nil
    end
  end

  ## Message preparation

  defp prepare(%Swoosh.Email{} = email, %Account{} = account) do
    with {:ok, to} <- recipients(email.to),
         {:ok, cc} <- recipients(email.cc),
         {:ok, bcc} <- recipients(email.bcc),
         true <- to ++ cc ++ bcc != [],
         {:ok, reply_to} <- reply_to(email.reply_to),
         {:ok, subject} <- subject(email.subject),
         true <- body?(email.text_body) and body?(email.html_body),
         true <- is_binary(email.text_body) or is_binary(email.html_body),
         true <- is_list(email.attachments) do
      {:ok,
       %{
         email
         | from: from(account, email.from),
           to: to,
           cc: cc,
           bcc: bcc,
           reply_to: reply_to,
           subject: subject,
           headers: with_message_id(headers(email.headers), account)
       }}
    else
      _ -> :error
    end
  end

  # From is always the account's address; the name is the account's, else the caller's.
  defp from(%Account{display_name: own, email_address: address}, caller_from) do
    caller =
      case caller_from do
        {name, _} -> name
        _ -> nil
      end

    case clean_name(own) || clean_name(caller) do
      nil -> {"", address}
      name -> {name, address}
    end
  end

  defp recipients(nil), do: {:ok, []}
  defp recipients(list) when is_list(list), do: list |> Enum.map(&recipient/1) |> all_ok()
  defp recipients(one), do: recipients([one])

  defp reply_to(nil), do: {:ok, nil}

  # One Reply-To address at most: a list of two or more is refused, not silently cut.
  defp reply_to(list) when is_list(list) do
    case recipients(list) do
      {:ok, []} -> {:ok, nil}
      {:ok, [one]} -> {:ok, one}
      _ -> :error
    end
  end

  defp reply_to(one), do: recipient(one)

  defp recipient({name, address}) do
    if address?(address), do: {:ok, {clean_name(name) || "", address}}, else: :error
  end

  defp recipient(address) when is_binary(address), do: recipient({nil, address})
  defp recipient(_), do: :error

  defp all_ok(results) do
    if Enum.all?(results, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(results, &elem(&1, 1))},
      else: :error
  end

  defp address?(a), do: Account.valid_email?(a)

  defp subject(nil), do: {:ok, nil}

  defp subject(s) when is_binary(s) do
    if String.valid?(s), do: {:ok, flatten(s)}, else: :error
  end

  defp subject(_), do: :error

  defp body?(nil), do: true
  defp body?(b), do: is_binary(b)

  # Caller headers are an allowlist: X-*, List-*, In-Reply-To, References, Message-ID,
  # Auto-Submitted and Precedence, with a token name and a text value (flattened).
  # Everything else (From, Sender, Resent-*, Return-Path, Content-*, Date, ...) is dropped.
  defp headers(map) when is_map(map) do
    for {name, value} <- map,
        is_binary(name) and Regex.match?(@header_name, name),
        allowed_header?(String.downcase(name)),
        is_binary(value) and String.valid?(value),
        into: %{},
        do: {name, flatten(value)}
  end

  defp headers(_), do: %{}

  @message_id ~r/\A<[!#-;=?-~]+@[!#-;=?-~]+>\z/

  # One Message-ID, under that exact name: the caller's when it is well formed, else
  # `<32 hex @ the account's domain>` (gen_smtp would otherwise use the local host name).
  defp with_message_id(headers, %Account{email_address: address}) do
    {ids, rest} = Map.split_with(headers, fn {k, _} -> String.downcase(k) == "message-id" end)

    id =
      case Map.values(ids) do
        [id] -> if Regex.match?(@message_id, id), do: id, else: new_message_id(address)
        _ -> new_message_id(address)
      end

    Map.put(rest, "Message-ID", id)
  end

  defp new_message_id(address) do
    [_, domain] = String.split(address, "@", parts: 2)
    "<" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower) <> "@" <> domain <> ">"
  end

  defp allowed_header?("x-" <> _), do: true
  defp allowed_header?("list-" <> _), do: true
  defp allowed_header?(name), do: name in @allowed_headers

  @doc false
  def flatten(text) do
    text
    |> String.replace(@fold, " ")
    |> String.replace(@control, "")
  end

  @doc false
  def clean_name(name) when is_binary(name) do
    if String.valid?(name) do
      name
      |> String.replace(@control, "")
      |> String.trim()
      |> String.slice(0, @name_max)
      |> case do
        "" -> nil
        n -> n
      end
    end
  end

  def clean_name(_), do: nil

  ## Delivery rows

  defp recipient_count(email), do: length(email.to) + length(email.cc) + length(email.bcc)

  defp addresses(list), do: Enum.map(list, fn {_name, address} -> address end)

  defp reply_to_text(nil), do: nil
  defp reply_to_text({_name, address}), do: address

  defp record(ctx, mode, status, reason, content) do
    {owner_type, owner_id} = ctx.owner || {nil, nil}

    row =
      struct(
        Delivery,
        Map.merge(content, %{
          account_id: ctx.account && ctx.account.id,
          owner_type: owner_type,
          owner_id: owner_id,
          mode: Atom.to_string(mode),
          status: Atom.to_string(status),
          reason: reason,
          context: context(ctx.opts),
          inserted_at: DateTime.utc_now()
        })
      )

    insert(ctx.repo, ctx.rp, row)
  end

  # The row is written from a supervised task on its own connection, so it survives a
  # caller's rollback and never touches the caller's transaction. Bounded; a failed or slow
  # write is logged without content and never changes the result.
  #
  # Inside a caller's transaction the task forgets its `$callers`: under an Ecto SQL
  # sandbox it would otherwise inherit (and queue behind) the caller's connection. Outside
  # one it keeps them, so sandboxed host tests see the row. Without a sandbox `$callers`
  # has no effect and the task always takes its own pool connection.
  @log_timeout 5_000

  defp insert(repo, rp, row) do
    detach = repo.in_transaction?()
    dynamic = repo.get_dynamic_repo()

    write = fn ->
      repo.put_dynamic_repo(dynamic)
      if detach, do: Process.delete(:"$callers")
      repo.insert!(row, rp)
      :ok
    end

    case SMTP.run_bounded(write, @log_timeout) do
      {:ok, :ok} -> :ok
      _ -> log_write_failed()
    end
  rescue
    _ -> log_write_failed()
  catch
    _, _ -> log_write_failed()
  end

  defp log_write_failed do
    Logger.warning("ex_mail_accounts: a delivery could not be recorded in mail_deliveries")
    :ok
  end

  defp context(opts) do
    case Keyword.get(opts, :context) do
      c when is_binary(c) ->
        if String.valid?(c) do
          case c |> String.replace(@control, "") |> String.slice(0, @context_max) do
            "" -> nil
            text -> text
          end
        end

      _ ->
        nil
    end
  end

  ## Telemetry

  defp meta(%{account: account, owner: owner}, mode, status),
    do: meta(account && account.id, owner && elem(owner, 0), mode, status)

  defp meta(account_id, owner_type, mode, status),
    do: %{account_id: account_id, owner_type: owner_type, mode: mode, status: status}
end
