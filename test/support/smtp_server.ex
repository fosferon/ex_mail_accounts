defmodule ExMailAccounts.TestSMTPServer do
  @moduledoc """
  Test-only in-process SMTP server on 127.0.0.1 (plain TCP, no TLS) built on
  `:gen_smtp_server`. AUTH PLAIN/LOGIN is accepted for one username/password; messages
  are recorded as `{from, to, data}` in an Agent. Modes: `:accept`, `:reject_auth`.

  The expected credentials live in the Agent, never in the session options, because
  gen_smtp logs session options at debug level and the leak assertions read the log.
  """
  @behaviour :gen_smtp_server_session

  @doc "Starts a server; returns `%{port, agent, name}`. Stop it with `stop/1` in on_exit."
  def start(opts) do
    # The server side logs SASL exchanges (base64 credentials) at debug. Leak checks are
    # about the client, so the server session module is held at :error.
    :ok = :logger.set_module_level(:gen_smtp_server_session, :error)

    {:ok, agent} =
      Agent.start(fn ->
        %{
          username: Keyword.fetch!(opts, :username),
          password: Keyword.fetch!(opts, :password),
          mode: Keyword.get(opts, :mode, :accept),
          messages: []
        }
      end)

    name = {__MODULE__, make_ref()}

    {:ok, _} =
      :gen_smtp_server.start(name, __MODULE__,
        address: {127, 0, 0, 1},
        port: 0,
        domain: ~c"localhost",
        sessionoptions: [callbackoptions: %{agent: agent}]
      )

    %{port: :ranch.get_port(name), agent: agent, name: name}
  end

  def stop(%{name: name, agent: agent}) do
    _ = :gen_smtp_server.stop(name)
    if Process.alive?(agent), do: Agent.stop(agent)
    :ok
  end

  def messages(%{agent: agent}), do: agent |> Agent.get(& &1.messages) |> Enum.reverse()

  @doc "A listener that accepts TCP and never writes a byte. Returns `%{port, pid}`."
  def start_silent do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, listen} =
          :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

        {:ok, port} = :inet.port(listen)
        send(parent, {:silent_port, self(), port})
        silent_accept(listen, [])
      end)

    receive do
      {:silent_port, ^pid, port} -> %{port: port, pid: pid}
    after
      2_000 -> raise "silent listener did not start"
    end
  end

  def stop_silent(%{pid: pid}) do
    Process.exit(pid, :kill)
    :ok
  end

  defp silent_accept(listen, held) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} -> silent_accept(listen, [socket | held])
      _ -> :ok
    end
  end

  # :gen_smtp_server_session callbacks

  @impl true
  def init(hostname, _count, _peer, %{agent: agent}) do
    {:ok, [hostname, " ESMTP test"], %{agent: agent}}
  end

  @impl true
  def handle_HELO(_hostname, state), do: {:ok, state}

  @impl true
  def handle_EHLO(_hostname, extensions, state),
    do: {:ok, extensions ++ [{~c"AUTH", ~c"PLAIN LOGIN"}], state}

  @impl true
  def handle_AUTH(type, username, credential, %{agent: agent} = state)
      when type in [:plain, :login] do
    expected = Agent.get(agent, & &1)

    if expected.mode == :accept and username == expected.username and
         credential == expected.password,
       do: {:ok, state},
       else: :error
  end

  def handle_AUTH(_type, _username, _credential, _state), do: :error

  @impl true
  def handle_STARTTLS(state), do: state

  @impl true
  def handle_MAIL(_from, state), do: {:ok, state}

  @impl true
  def handle_MAIL_extension(_ext, state), do: {:ok, state}

  @impl true
  def handle_RCPT(_to, state), do: {:ok, state}

  @impl true
  def handle_RCPT_extension(_ext, state), do: {:ok, state}

  @impl true
  def handle_DATA(from, to, data, %{agent: agent} = state) do
    Agent.update(agent, fn s -> %{s | messages: [{from, to, data} | s.messages]} end)
    {:ok, "1", state}
  end

  @impl true
  def handle_RSET(state), do: state

  @impl true
  def handle_VRFY(_address, state), do: {:error, "252 VRFY disabled", state}

  @impl true
  def handle_other(verb, _args, state),
    do: {["500 Error: command not recognized : '", verb, "'"], state}

  @impl true
  def handle_info(_info, state), do: {:noreply, state}

  @impl true
  def handle_error(_class, _details, state), do: {:ok, state}

  @impl true
  def code_change(_old, state, _extra), do: {:ok, state}

  @impl true
  def terminate(reason, state), do: {:ok, reason, state}
end
