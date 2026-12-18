# frozen_string_literal: true

require 'spec_helper'

RSpec.describe CanonicalNetResolver do
  def create_server
    Tables::Server.create!(
      name: 'NETLOGGER',
      host: 'www.netlogger.org',
      state: 'Public',
      is_public: true,
      net_list_fetched_at: Time.now,
      updated_at: Time.now
    )
  end

  def create_active_net(server:, canonical_net:, name:, started_at: Time.now, frequency: '146.52', band: '2m')
    Tables::Net.create!(
      server:,
      canonical_net:,
      host: server.host,
      name:,
      frequency:,
      mode: 'FM',
      band:,
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      im_enabled: true,
      started_at:
    )
  end

  def create_closed_net(canonical_net:, name:, started_at:, ended_at: started_at + 1.hour, frequency: '146.52', band: '2m')
    Tables::ClosedNet.create!(
      canonical_net:,
      name:,
      frequency:,
      mode: 'FM',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      band:,
      started_at:,
      ended_at:,
      host: 'www.netlogger.org',
      checkin_count: 0,
      message_count: 0,
      monitor_count: 0
    )
  end

  before do
    Tables::FavoriteNet.delete_all
    Tables::ClosedNet.delete_all
    Tables::Net.delete_all
    Tables::CanonicalNet.delete_all
    Tables::IgnoredCanonicalNetSuggestion.delete_all
    Tables::SuggestedCanonicalNetMerge.delete_all
    Tables::Server.delete_all
  end

  describe '.resolve' do
    it 'resolves by canonical name, active alias, and closed alias' do
      server = create_server
      canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
      create_active_net(server:, canonical_net:, name: 'Metro WX')

      expect(described_class.resolve('Metro Weather Net')).to eq(canonical_net)
      expect(described_class.resolve('Metro WX')).to eq(canonical_net)

      Tables::Net.delete_all
      closed_net = create_closed_net(canonical_net:, name: 'Metro WX', started_at: 1.day.ago)

      expect(described_class.resolve('Metro WX')).to eq(canonical_net)
      expect(closed_net.canonical_net).to eq(canonical_net)
    end
  end

  describe '.representative_for' do
    it 'prefers an active net over a closed net' do
      server = create_server
      canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
      active_net = create_active_net(server:, canonical_net:, name: 'Metro WX')
      create_closed_net(canonical_net:, name: 'Metro Weather Net', started_at: 1.day.ago)

      expect(described_class.representative_for(canonical_net)).to eq(type: :active, record: active_net)
    end

    it 'falls back to the newest closed net when no active net exists' do
      canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
      older = create_closed_net(canonical_net:, name: 'Metro WX', started_at: 3.days.ago)
      newer = create_closed_net(canonical_net:, name: 'Metro Weather Net', started_at: 1.day.ago)

      expect(described_class.representative_for(canonical_net)).to eq(type: :closed, record: newer)
      expect(older).not_to eq(newer)
    end
  end

  describe 'automatic matching' do
    let(:original) { Tables::CanonicalNet.create!(canonical_name: 'Mid Counties Traffic Net') }

    before do
      create_closed_net(canonical_net: original, name: original.canonical_name, started_at: 2.days.ago)
    end

    it 'links a formatting variant without a trailing Net and preserves its logged name' do
      name = 'MID-COUNTIES Traffic'
      net = create_active_net(server: create_server, canonical_net: nil, name:)
      expect(net.canonical_net).to eq(original)
      expect(net.reload.name).to eq(name)
      expect(described_class.resolve(name)).to eq(original)
    end

    it 'links a closed session with an added standalone Net' do
      original.update!(canonical_name: 'Mid Counties Traffic')
      net = create_closed_net(canonical_net: nil, name: 'MidCounties Traffic Net', started_at: Time.now)
      expect(net.canonical_net).to eq(original)
    end

    it 'leaves other frequencies, modes, bands and session qualifiers separate' do
      [{ frequency: '146.88' }, { band: '70cm' }, { mode: 'SSB' }, { name: 'Mid Counties Traffic Late' }].each do |attrs|
        net = Tables::Net.new({ name: 'Mid-Counties Traffic', band: '2m', frequency: '146.52', mode: 'FM' }.merge(attrs))
        expect(described_class.for_session!(net)).not_to eq(original)
        Tables::CanonicalNet.where.not(id: original.id).delete_all
      end
    end

    it 'keeps conflicting clubs separate' do
      first = Tables::Club.create!(name: 'East')
      second = Tables::Club.create!(name: 'West')
      original.update!(club: first)
      net = Tables::Net.new(name: 'Mid-Counties Traffic', band: '2m', frequency: '146.52', mode: 'FM', club: second)
      expect(described_class.for_session!(net)).not_to eq(original)
    ensure
      first&.destroy!
      second&.destroy!
    end

    it 'keeps test sessions separate even when their formatting matches' do
      original.update!(canonical_name: 'Mid Counties Traffic Test')
      net = create_active_net(server: create_server, canonical_net: nil, name: 'Mid-Counties Traffic (TEST)')
      expect(net.canonical_net).not_to eq(original)
    end

    it 'respects ignored pairs' do
      name = 'Mid-Counties Traffic'
      signature = described_class.suggestion_signature('146.52', '2m', [original.canonical_name, name])
      Tables::IgnoredCanonicalNetSuggestion.create!(signature:)
      expect(create_active_net(server: create_server, canonical_net: nil, name:).canonical_net).not_to eq(original)
    end

    it 'does not choose between competing identities' do
      other = Tables::CanonicalNet.create!(canonical_name: 'MidCounties Traffic Net')
      create_closed_net(canonical_net: other, name: other.canonical_name, started_at: 1.day.ago)
      net = create_active_net(server: create_server, canonical_net: nil, name: 'Mid-Counties Traffic')
      expect([original, other]).not_to include(net.canonical_net)
    end
  end

  describe '.computed_suggestions' do
    it 'hides test aliases in the existing cache and in the admin count' do
      ids = ['Metro Weather', 'Metro Weather Net'].map do |name|
        Tables::CanonicalNet.create!(canonical_name: name).id
      end
      Tables::SuggestedCanonicalNetMerge.create!(
        signature: 'old', canonical_net_ids: ids.to_json, raw_names: ['Metro Weather', 'Metro Weather TEST'].to_json,
        band: '2m', frequency: '146.52', normalized_name: 'metro weather'
      )
      expect(described_class.suggestions).to be_empty
      expect(described_class.suggestion_count).to eq(0)
    end

    it 'filters test markers before clustering while retaining contest names' do
      ['Propagation Group Roundtable', 'TESTPropagation Group Roundtable', 'Propagation Group Roundtable (test)',
       'County Contest Group', 'County Contest Group Net'].each do |name|
        group = Tables::CanonicalNet.create!(canonical_name: name)
        create_closed_net(canonical_net: group, name:, started_at: 2.days.ago)
      end
      described_class.rebuild_cached_suggestions!
      expect(described_class.suggestion_count).to eq(1)
      expect(described_class.suggestions.first.raw_names).to contain_exactly('County Contest Group', 'County Contest Group Net')
    end

    it 'suggests merges for similar names on the same frequency and band' do
      server = create_server
      first = Tables::CanonicalNet.create!(canonical_name: 'Mid Counties Traffic Net')
      second = Tables::CanonicalNet.create!(canonical_name: 'Mid Counties Traffic Net Late')
      create_active_net(server:, canonical_net: first, name: first.canonical_name, frequency: '146.88', band: '2m')
      create_active_net(server:, canonical_net: second, name: second.canonical_name, frequency: '146.88', band: '2m')

      suggestions = described_class.computed_suggestions

      expect(suggestions.size).to eq(1)
      expect(suggestions.first.canonical_nets.map(&:canonical_name)).to eq(
        ['Mid Counties Traffic Net', 'Mid Counties Traffic Net Late']
      )
      expect(suggestions.first.raw_names).to include('Mid Counties Traffic Net', 'Mid Counties Traffic Net Late')
    end
  end
end
