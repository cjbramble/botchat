defmodule Chat.Repo.Migrations.AddPersonaToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      # How a bot talks, copied from its personas file. Services have none.
      add :persona, :string
    end
  end
end
