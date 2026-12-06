defmodule ExMailAccounts.SMTP do
  @moduledoc """
  SMTP transport: per-call Swoosh adapter options, a bounded send, and a bounded session
  probe for the connection test.

  All network work runs in a task under `ExMailAccounts.TaskSupervisor`, started with
  `async_nolink` and cut off with `:brutal_kill` at the bound. `gen_smtp_client` reads
  server replies with a hardcoded twenty-minute timeout, so the bound has to be imposed
  from outside; a crash or hang in the task never reaches the caller.

  Errors leave this module only as `ExMailAccounts.Redact` text.
  """

  alias ExMailAccounts.{Account, Redact}

  @deliver_timeout 30_000
  @probe_timeout 15_000
  @connect_timeout 10_000

  @doc """
  Swoosh SMTP adapter options for `account` with `password`.

  `ssl: true` is implicit TLS (typically 465): the peer-verification options go in both
  `tls_options` and `sockopts` (gen_smtp uses `sockopts` for the initial SSL connect), and
  `tls` is forced to `:never` because a session that is already encrypted is not offered
  STARTTLS again. Without SSL, `tls` comes from settings (`"always"` when unset).
  """
  @spec adapter_options(Account.t(), String.t()) :: keyword
  def adapter_options(%Account{settings: settings}, password) do
    settings = if is_map(settings), do: settings, else: %{}
    host = trim(settings["host"])
    ssl = settings["ssl"] == true
    tls = if ssl, do: :never, else: tls(settings["tls"])
    verify = verify_options(host)

    base = [
      relay: host,
      port: settings["port"],
      username: trim(settings["username"]),
      password: password,
      ssl: ssl,
      tls: tls,
      auth: :always,
      retries: 1,
      no_mx_lookups: true,
      tls_options: verify
    ]

    if ssl, do: base ++ [sockopts: verify], else: base
  end

  @doc """
  Sends `email` through `Swoosh.Adapters.SMTP` with `options` (from `adapter_options/2`),
  bounded at `timeout` ms (default 30 s). Returns `:ok` or `{:error, redacted_text}`.
  """
  @spec deliver(Swoosh.Email.t(), keyword, pos_integer) :: :ok | {:error, String.t()}
  def deliver(email, options, timeout \\ @deliver_timeout) do
    case run_bounded(fn -> Swoosh.Adapters.SMTP.deliver(email, options) end, timeout) do
      {:ok, {:ok, _receipt}} -> :ok
      {:ok, {:error, reason}} -> {:error, Redact.reason(reason)}
      {:ok, _other} -> {:error, "delivery failed"}
      :timeout -> {:error, "timeout"}
      {:error, :crashed} -> {:error, "delivery failed"}
    end
  end

  @doc """
  Opens an SMTP session (connect, EHLO, STARTTLS/SSL per options, AUTH) and closes it;
  no message is sent. `options` are `adapter_options/2` output. Options:

    * `:timeout` – overall bound in ms (default 15 s)
    * `:connect_to` – `{host, port}` to dial instead of the configured endpoint; the
      reported mismatch messages still describe the configured settings

  Returns `:ok` or `{:error, text}`; the text is redacted or one of the fixed
  explanations below.
  """
  @spec probe(keyword, keyword) :: :ok | {:error, String.t()}
  def probe(options, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @probe_timeout)
    port = options[:port]
    ssl = options[:ssl] == true

    with :ok <- validate_relay(options[:relay]),
         :ok <- validate_port(port) do
      dial =
        options
        |> Keyword.put(:retries, 0)
        |> Keyword.put(:timeout, min(@connect_timeout, timeout))
        |> connect_to(Keyword.get(opts, :connect_to))

      case run_bounded(fn -> open_and_close(dial) end, timeout) do
        {:ok, :ok} -> :ok
        {:ok, {:error, reason}} -> {:error, Redact.reason(reason)}
        {:ok, _other} -> {:error, "delivery failed"}
        :timeout -> {:error, silence_message(port, ssl)}
        {:error, :crashed} -> {:error, "delivery failed"}
      end
    end
  end

  @doc false
  # Runs `fun` in a supervised, unlinked task. `{:ok, value}`, `:timeout` (killed at the
  # bound) or `{:error, :crashed}`. Exceptions are caught inside the task so no crash
  # report (which could print the raised message) is ever logged.
  @spec run_bounded((-> term), timeout) :: {:ok, term} | :timeout | {:error, :crashed}
  def run_bounded(fun, timeout) do
    task =
      Task.Supervisor.async_nolink(ExMailAccounts.TaskSupervisor, fn ->
        try do
          {:done, fun.()}
        rescue
          _ -> :crashed
        catch
          _kind, _reason -> :crashed
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:done, value}} -> {:ok, value}
      {:ok, :crashed} -> {:error, :crashed}
      {:exit, _reason} -> {:error, :crashed}
      nil -> :timeout
    end
  end

  @doc false
  # Port 465 (and 993) is implicit TLS: the server waits for a TLS handshake and says
  # nothing to a plain connection, so silence there almost always means SSL is off.
  @spec silence_message(term, boolean) :: String.t()
  def silence_message(port, false) when port in [465, 993] do
    "Port #{port} expects an encrypted connection from the very first byte, and this " <>
      "account is set to connect in plain text, so the server never answers. Turn SSL on " <>
      "for this port, or use the STARTTLS port (usually 587) instead."
  end

  def silence_message(_port, _ssl) do
    "The server accepted the connection but never answered. That is usually a service " <>
      "on the port that does not speak SMTP."
  end

  defp open_and_close(options) do
    case :gen_smtp_client.open(options) do
      {:ok, socket} ->
        _ = safe_close(socket)
        :ok

      {:error, type, detail} ->
        {:error, {type, detail}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp safe_close(socket) do
    :gen_smtp_client.close(socket)
  catch
    _, _ -> :ok
  end

  defp connect_to(options, {host, port}) when is_binary(host) and is_integer(port),
    do: options |> Keyword.put(:relay, host) |> Keyword.put(:port, port)

  defp connect_to(options, _), do: options

  defp validate_relay(relay) when is_binary(relay) and relay != "", do: :ok

  defp validate_relay(_),
    do: {:error, "No server address is set for this mailbox. Fill in the host and save."}

  defp validate_port(port) when is_integer(port) and port in 1..65_535, do: :ok

  defp validate_port(port) when is_integer(port),
    do: {:error, "#{port} is not a usable port number."}

  defp validate_port(_), do: {:error, "No usable port number is set for this mailbox."}

  defp verify_options(host) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: if(is_binary(host), do: String.to_charlist(host), else: :disable),
      depth: 99,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]
  end

  defp tls("never"), do: :never
  defp tls("if_available"), do: :if_available
  defp tls(_), do: :always

  defp trim(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> t
    end
  end

  defp trim(_), do: nil
end
