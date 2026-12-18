module Tables
  class CanonicalNetEvent < ActiveRecord::Base
    belongs_to :canonical_net, optional: true

    def self.record!(target, **attributes)
      create!(canonical_net: target, canonical_name: target.canonical_name, **attributes)
    end
  end
end
