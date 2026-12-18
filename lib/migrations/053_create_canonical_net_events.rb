class CreateCanonicalNetEvents < ActiveRecord::Migration[7.0]
  def change
    create_table :canonical_net_events do |t|
      # Keep the original identity and names even after a later merge or deletion.
      t.bigint :canonical_net_id, null: false
      t.string :canonical_name, null: false
      t.json :source_names, null: false
      t.string :kind, null: false
      t.string :actor
      t.string :frequency
      t.string :band
      t.string :mode
      t.datetime :created_at, null: false
      t.index [:created_at, :id]
      t.index [:kind, :created_at, :id]
      t.index :canonical_net_id
    end
  end
end
