# frozen_string_literal: true

# Registro de acciones remotas sobre los equipos: quien, que, cuando y resultado.
class GeimserRemoteAction < ActiveRecord::Base
  self.table_name = 'geimser_remote_actions'

  LABELS = {
    'control'  => 'Tomó control',
    'shutdown' => 'Apagó el equipo',
    'wake'     => 'Encendió el equipo',
    'query'    => 'Consultó el equipo',
  }.freeze

  class << self
    def ensure_table
      return if connection.table_exists?(table_name)

      connection.create_table(table_name) do |table|
        table.integer :user_id
        table.string :user_login
        table.string :action, null: false
        table.string :mesh_node_id
        table.string :asset_name
        table.string :result
        table.string :ip
        table.datetime :created_at, null: false
      end
      connection.add_index table_name, %i[mesh_node_id created_at], name: 'idx_geimser_remote_actions_node'
    end

    # Un fallo del registro no debe impedir la accion, pero queda en el log.
    def record(user:, action:, asset:, result:, ip:)
      ensure_table
      create!(
        user_id: user&.id, user_login: user&.login, action: action, mesh_node_id: asset&.mesh_node_id,
        asset_name: asset&.name, result: result.to_s.truncate(250), ip: ip, created_at: Time.now.utc
      )
    rescue StandardError => e
      Rails.logger.error("Geimser remote action not recorded: user=#{user&.id} action=#{action} node=#{asset&.mesh_node_id} #{e.class}: #{e.message}")
    end

    def recent(mesh_node_id, limit = 10)
      ensure_table
      where(mesh_node_id: mesh_node_id).order(created_at: :desc).limit(limit).map do |row|
        { label: LABELS[row.action] || row.action, user: row.user_login, result: row.result, created_at: row.created_at.iso8601 }
      end
    end
  end
end
