defmodule ExMailAccounts.Redact do
  @moduledoc """
  Reduces SMTP error terms to a short fixed text that is safe to store and show.

  Only known `gen_smtp` / Swoosh shapes are recognised; every result is one of a fixed set
  of literals. No part of the input term is ever interpolated, because error terms can
  carry server replies, option lists and (through a raise) the settings and password.
  """

  @spec reason(term) :: String.t()
  def reason(term) do
    classify(term)
  rescue
    _ -> "delivery failed"
  end

  @doc """
  Like `reason/1`, with the configured `:port` and `:ssl` as context: a TLS failure with
  SSL on a STARTTLS port (587, 25) names the mismatch. Interpolates only an integer port.
  """
  @spec reason(term, keyword) :: String.t()
  def reason(term, context) do
    case {reason(term), context[:port], context[:ssl]} do
      {"TLS negotiation failed", port, true} when port in [587, 25] ->
        "port #{port} expects STARTTLS; turn SSL off for this port (or use 465 with SSL)"

      {text, _, _} ->
        text
    end
  rescue
    _ -> "delivery failed"
  end

  # Wrappers: {:error, type, detail} from gen_smtp, {:error, x}, {type, detail} from Swoosh.
  defp classify({:error, type, detail}) when is_atom(type), do: classify({type, detail})
  defp classify({:error, inner}), do: classify(inner)

  defp classify({session, inner}) when session in [:retries_exceeded, :no_more_hosts, :send],
    do: classify(inner)

  # Host failures (gen_smtp host_failure()).
  defp classify({:network_failure, _host, inner}), do: network(inner)
  defp classify({:network_failure, inner}), do: network(inner)
  defp classify({:permanent_failure, _host, detail}), do: permanent(detail)
  defp classify({:permanent_failure, detail}), do: permanent(detail)
  defp classify({:temporary_failure, _host, detail}), do: temporary(detail)
  defp classify({:temporary_failure, detail}), do: temporary(detail)
  defp classify({:missing_requirement, _host, req}), do: missing(req)
  defp classify({:missing_requirement, req}), do: missing(req)
  defp classify({:unexpected_response, _host, _}), do: "unexpected server response"
  defp classify({:unexpected_response, _}), do: "unexpected server response"

  # check_options errors from gen_smtp_client.
  defp classify({:bad_option, :no_relay}), do: "host not set"
  defp classify({:bad_option, :invalid_port}), do: "invalid port"
  defp classify({:bad_option, :no_credentials}), do: "username or password not set"

  defp classify(:no_more_hosts), do: "host not found"
  defp classify({:tls_alert, _} = alert), do: network(alert)
  defp classify(atom) when is_atom(atom), do: network(atom)
  defp classify(_), do: "delivery failed"

  defp network({:error, reason}), do: network(reason)
  defp network(:econnrefused), do: "connection refused"
  defp network(:timeout), do: "timeout"
  defp network(:etimedout), do: "timeout"
  defp network(:nxdomain), do: "host not found"
  defp network({:tls_alert, _}), do: "TLS negotiation failed"
  defp network(:closed), do: "connection closed by server"
  defp network(:econnreset), do: "connection closed by server"
  defp network(:ehostunreach), do: "host unreachable"
  defp network(:enetunreach), do: "host unreachable"
  defp network(_), do: "delivery failed"

  defp permanent(:auth_failed), do: "authentication failed"
  defp permanent(:ssl_not_started), do: "TLS negotiation failed"
  defp permanent("535" <> _), do: "authentication failed"
  defp permanent("530" <> _), do: "authentication required"
  defp permanent(_), do: "delivery failed"

  defp temporary(:tls_failed), do: "TLS negotiation failed"
  defp temporary("454" <> _), do: "temporary authentication failure"
  defp temporary(_), do: "temporary server failure"

  # gen_smtp raises missing_requirement when WE require something the server did not offer.
  defp missing(:tls), do: "server does not offer TLS (STARTTLS)"
  defp missing(:auth), do: "server does not offer authentication (it may require TLS first)"
  defp missing(_), do: "delivery failed"
end
