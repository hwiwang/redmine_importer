# frozen_string_literal: true

class AddProjectIdToImportInProgresses < ActiveRecord::Migration[6.1]
  def change
    return if column_exists?(:import_in_progresses, :project_id)

    add_column :import_in_progresses, :project_id, :integer
    add_index :import_in_progresses, %i[user_id project_id]
  end
end
