defmodule ExMailAccounts.SMTP do
  @moduledoc false
  # SMTP transport: per-call Swoosh adapter options, a bounded send, and a bounded session
  # probe for the connection test.
  #
  # All network work runs in a task under `ExMailAccounts.TaskSupervisor`, started with
  # `async_nolink` and cut off with `:brutal_kill` at the bound. `gen_smtp_client` reads
  # server replies with a hardcoded twenty-minute timeout, so the bound has to be imposed
  # from outside; a crash or hang in the task never reaches the caller.
  #
  # No plain-text AUTH to a remote server: without SSL, a relay that is not a loopback
  # address (`127.0.0.0/8`, `::1`, `localhost`) always gets `tls: :always`, whatever the
  # stored `"tls"` says. The stored `"never"`/`"if_available"` is honoured only on loopback
  # (a local relay or mail catcher). With SSL, `tls` is `:never` (already encrypted).
  #
  # Errors leave this module only as `ExMailAccounts.Redact` text or the fixed messages
  # below.

  alias ExMailAccounts.{Account, Redact}

  @deliver_timeout 30_000
  @probe_timeout 15_000
  @connect_timeout 10_000
  @send_timeout "timeout (the message may have been sent)"

  @doc """
  Swoosh SMTP adapter options for `account` with `password`, or `{:error, text}`.

  `ssl: true` is implicit TLS (typically 465): the peer-verification options go in both
  `tls_options` and `sockopts` (gen_smtp uses `sockopts` for the initial SSL connect), and
  `tls` is `:never`. Without SSL, see the module comment for how `tls` is chosen. `retries: 0`:
  the send bound caps the time, and a retry after DATA could deliver the message twice.
  Never raises.
  """
  @spec adapter_options(Account.t(), String.t()) :: {:ok, keyword} | {:error, String.t()}
  def adapter_options(%Account{settings: settings}, password) do
    settings = if is_map(settings), do: settings, else: %{}
    host = trim(settings["host"])
    ssl = settings["ssl"] == true

    tls =
      cond do
        ssl -> :never
        loopback?(host) -> tls(settings["tls"])
        true -> :always
      end

    with {:ok, verify} <- verify_options(host) do
      base = [
        relay: host,
        port: settings["port"],
        username: trim(settings["username"]),
        password: password,
        ssl: ssl,
        tls: tls,
        auth: :always,
        retries: 0,
        no_mx_lookups: true,
        tls_options: verify
      ]

      {:ok, if(ssl, do: base ++ [sockopts: verify], else: base)}
    end
  end

  def adapter_options(_, _), do: {:error, "the stored settings are incomplete or malformed"}

  @doc """
  Sends `email` through `Swoosh.Adapters.SMTP` with `options` (from `adapter_options/2`),
  bounded at `timeout` ms (default 30 s). Returns `:ok` or `{:error, text}`.
  A second line of defence behind `capability/2`: unless the app env ceiling is `:real`
  it sends nothing and returns `{:error, "sending is disabled on this host"}`. A timeout
  (the bound, or a socket timeout) is `"timeout (the message may have been sent)"`: the
  session may have been cut off after the server accepted the message.
  """
  @spec deliver(Swoosh.Email.t(), keyword, pos_integer) :: :ok | {:error, String.t()}
  def deliver(email, options, timeout \\ @deliver_timeout) do
    if ExMailAccounts.Mode.max_mode([]) == :real,
      do: send_bounded(email, options, timeout),
      else: {:error, "sending is disabled on this host"}
  end

  defp send_bounded(email, options, timeout) do
    port = options[:port]
    ssl = options[:ssl] == true

    case run_bounded(fn -> Swoosh.Adapters.SMTP.deliver(email, options) end, timeout) do
      {:ok, {:ok, _receipt}} ->
        :ok

      {:ok, {:error, reason}} ->
        {:error, send_reason(Redact.reason(reason, port: port, ssl: ssl))}

      {:ok, _other} ->
        {:error, "delivery failed"}

      :timeout ->
        {:error, @send_timeout}

      {:error, :crashed} ->
        {:error, "delivery failed"}
    end
  end

  # A send cut off by a timeout may have reached the server: say so.
  defp send_reason("timeout"), do: @send_timeout
  defp send_reason(text), do: text

  @doc """
  Opens an SMTP session (connect, EHLO, STARTTLS/SSL per options, AUTH) and closes it;
  no message is sent. `options` are `adapter_options/2` output. Options:

    * `:timeout` – overall bound in ms (default 15 s)
    * `:connect_to` – `{host, port}` to dial instead of the configured endpoint. Honoured
      only when `config :ex_mail_accounts, allow_connect_to: true` (test configuration);
      otherwise ignored. Messages still describe the configured settings.

  Returns `:ok` or `{:error, text}`.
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
        {:ok, {:error, reason}} -> {:error, Redact.reason(reason, port: port, ssl: ssl)}
        {:ok, _other} -> {:error, "delivery failed"}
        :timeout -> {:error, timeout_message(port, ssl, timeout)}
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
  # What to say when the bound is hit. Interpolates integers only.
  @spec timeout_message(term, boolean, non_neg_integer) :: String.t()
  def timeout_message(_port, true, timeout_ms) when is_integer(timeout_ms) do
    seconds = max(1, div(timeout_ms + 999, 1000))
    "the server did not finish the session within #{seconds} seconds"
  end

  def timeout_message(port, ssl, _timeout_ms), do: silence_message(port, ssl == true)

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

  defp connect_to(options, {host, port}) when is_binary(host) and is_integer(port) do
    if Application.get_env(:ex_mail_accounts, :allow_connect_to, false) == true,
      do: options |> Keyword.put(:relay, host) |> Keyword.put(:port, port),
      else: options
  end

  defp connect_to(options, _), do: options

  defp validate_relay(relay) when is_binary(relay) and relay != "", do: :ok

  defp validate_relay(_),
    do: {:error, "No server address is set for this mailbox. Fill in the host and save."}

  defp validate_port(port) when is_integer(port) and port in 1..65_535, do: :ok

  defp validate_port(port) when is_integer(port),
    do: {:error, "#{port} is not a usable port number."}

  defp validate_port(_), do: {:error, "No usable port number is set for this mailbox."}

  defp loopback?(host) when is_binary(host) do
    if String.downcase(host) == "localhost" do
      true
    else
      case :inet.parse_strict_address(String.to_charlist(host)) do
        {:ok, {127, _, _, _}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
        _ -> false
      end
    end
  end

  defp loopback?(_), do: false

  defp verify_options(host) do
    {:ok,
     [
       verify: :verify_peer,
       cacerts: :public_key.cacerts_get(),
       server_name_indication: if(is_binary(host), do: String.to_charlist(host), else: :disable),
       depth: 99,
       customize_hostname_check: [
         match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
       ]
     ]}
  rescue
    _ -> {:error, "no system CA certificates available"}
  catch
    _, _ -> {:error, "no system CA certificates available"}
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
