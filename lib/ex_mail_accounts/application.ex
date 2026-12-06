defmodule ExMailAccounts.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [{Task.Supervisor, name: ExMailAccounts.TaskSupervisor}]
    Supervisor.start_link(children, strategy: :one_for_one, name: ExMailAccounts.Supervisor)
  end
end
