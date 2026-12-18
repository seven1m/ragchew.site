# frozen_string_literal: true

require 'digest'
require 'json'

class CanonicalNetMerge
  SESSIONS = { 'active' => Tables::Net, 'closed' => Tables::ClosedNet }.freeze

  def initialize(plan)
    raise 'Empty plan' unless plan.is_a?(Array) && plan.any?

    @plan = plan
    @mapping = {}
    plan.each do |group|
      target, sources, name = group.values_at('target', 'sources', 'name')
      raise 'Invalid group' unless sources.is_a?(Array) && sources.any? && name.is_a?(String) && name.present? && name == name.strip

      [target, *sources].each do |id|
        raise 'Invalid or overlapping groups' unless id.is_a?(Integer) && id.positive? && !@mapping.key?(id)

        @mapping[id] = target
      end
    end
    names = plan.map { |group| group.fetch('name').downcase }
    raise 'Duplicate destination names' unless names.uniq == names
  end

  def preview
    with_snapshot { |snapshot, _nets| JSON.generate(snapshot) }
  end

  def apply!(reviewed)
    with_snapshot do |snapshot, nets|
      raise 'Plan or data changed' unless JSON.parse(JSON.generate(snapshot)) == reviewed

      @plan.each do |group|
        target = nets.fetch(group.fetch('target'))
        sources = nets.values_at(*group.fetch('sources'))
        target.merge!(other_groups: sources, canonical_name: group.fetch('name'), actor: 'admin via rake')
        raise 'Destination changed' unless target.reload.canonical_name == group.fetch('name')
      end
      verify!(snapshot)
    end
  end

  private

  def rows(model)
    model.where(canonical_net_id: @mapping.keys).order(:id)
  end

  def with_snapshot
    Tables::CanonicalNet.transaction do
      nets = Tables::CanonicalNet.where(id: @mapping.keys).order(:id).lock.index_by(&:id)
      raise 'Missing canonical net' unless nets.size == @mapping.size

      @plan.each do |group|
        target, sources, name = group.values_at('target', 'sources', 'name')
        members = nets.values_at(target, *sources)
        raise 'Conflicting clubs' if members.filter_map(&:club_id).uniq.size > 1
        raise 'Use the existing destination' if Tables::CanonicalNet.where(canonical_name: name).where.not(id: target).exists?
      end

      snapshot = SESSIONS.transform_values { |model| rows(model).lock.pluck(:id, :canonical_net_id) }
      snapshot['plan'] = @plan
      snapshot['nets'] = nets.values.map(&:attributes)
      snapshot['favorites'] = rows(Tables::FavoriteNet).lock.map(&:attributes)
      snapshot['digest'] = Digest::SHA256.hexdigest(JSON.generate(snapshot))
      yield snapshot, nets
    end
  end

  def verify!(snapshot)
    survivors = Tables::CanonicalNet.where(id: @mapping.keys).order(:id).ids
    raise 'Unexpected survivors' unless survivors == @mapping.values.uniq.sort

    SESSIONS.each do |key, model|
      expected = snapshot.fetch(key).map { |id, old| [id, @mapping.fetch(old)] }
      raise 'Session mismatch' unless rows(model).pluck(:id, :canonical_net_id) == expected
    end
    expected = snapshot.fetch('favorites').map { |f| [f.fetch('user_id'), @mapping.fetch(f.fetch('canonical_net_id'))] }
    raise 'Favorite mismatch' unless rows(Tables::FavoriteNet).pluck(:user_id, :canonical_net_id).sort == expected.uniq.sort
  end
end
