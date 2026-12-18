# frozen_string_literal: true

require 'spec_helper'
require 'rake'

extend Rake::DSL
load File.expand_path('../../lib/tasks/canonical_nets.rake', __dir__)

RSpec.describe 'canonical nets' do
  def session_env_for(user)
    { 'rack.session' => { user_id: user.id } }
  end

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

  def create_active_net(server:, canonical_net:, name:, club: nil)
    Tables::Net.create!(
      server:,
      canonical_net:,
      club:,
      host: server.host,
      name:,
      frequency: '146.52',
      mode: 'FM',
      band: '2m',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      im_enabled: true,
      started_at: Time.now
    )
  end

  def create_closed_net(canonical_net:, name:, started_at:, club: nil)
    Tables::ClosedNet.create!(
      canonical_net:,
      club:,
      name:,
      frequency: '146.52',
      mode: 'FM',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      band: '2m',
      started_at:,
      ended_at: started_at + 1.hour,
      host: 'www.netlogger.org',
      checkin_count: 0,
      message_count: 0,
      monitor_count: 0
    )
  end

  before do
    Tables::CanonicalNetEvent.delete_all
    Tables::FavoriteNet.delete_all
    Tables::ClosedNet.delete_all
    Tables::Net.delete_all
    Tables::CanonicalNet.delete_all
    Tables::Club.delete_all
    Tables::SuggestedCanonicalNetMerge.delete_all
    Tables::IgnoredCanonicalNetSuggestion.delete_all
    Tables::Server.delete_all
    Tables::User.delete_all
  end

  describe 'canonical net tasks' do
    def run_task(name, input)
      previous = [$stdin, $stdout]
      $stdin = StringIO.new(input)
      $stdout = StringIO.new
      task = Rake::Task["canonical_nets:#{name}"]
      task.reenable
      task.invoke
      $stdout.string
    ensure
      $stdin, $stdout = previous
    end

    let(:target) { Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net') }
    let(:source) { Tables::CanonicalNet.create!(canonical_name: 'Metro WX') }
    let(:plan) { [{ target: target.id, sources: [source.id], name: 'Metro Weather' }].to_json }

    it 'finds aliases and counts the entire group without counting unrelated nets' do
      create_active_net(server: create_server, canonical_net: source, name: "Metro's EchoLink")
      create_closed_net(canonical_net: source, name: 'Local WX', started_at: Time.now)
      create_closed_net(canonical_net: target, name: 'Other Net', started_at: Time.now)
      result = JSON.parse(run_task(:investigate, "Metro's Echo|patrol"))
      expect(result).to include('id' => source.id, 'sessions' => 2, 'spellings' => 2)
    end

    it 'previews without writing and applies the saved snapshot with deduplicated favorites' do
      user = create_user(call_sign: 'K1FAVE')
      [target, source].each { |net| Tables::FavoriteNet.create!(user:, canonical_net: net) }
      active = create_active_net(server: create_server, canonical_net: source, name: 'Metro WX')
      closed = create_closed_net(canonical_net: source, name: 'Local WX', started_at: Time.now)
      preview = run_task(:preview_merge, plan)
      expect(Tables::CanonicalNetEvent.count).to eq(0)
      expect(active.reload.canonical_net_id).to eq(source.id)
      run_task(:apply_merge, preview)
      expect(active.reload.canonical_net_id).to eq(target.id)
      expect(closed.reload.canonical_net_id).to eq(target.id)
      expect(user.favorite_nets.sole.net_name).to eq('Metro Weather')
      expect(Tables::CanonicalNetEvent.sole.kind).to eq('manual')
    end

    it 'rejects an edited plan and new sessions after preview' do
      preview = run_task(:preview_merge, plan)
      edited = JSON.parse(preview)
      edited['plan'].first['name'] = 'Changed'
      expect { run_task(:apply_merge, edited.to_json) }.to raise_error('Plan or data changed')
      create_closed_net(canonical_net: source, name: 'Local WX', started_at: Time.now)
      expect { run_task(:apply_merge, preview) }.to raise_error('Plan or data changed')
      expect(Tables::CanonicalNet.count).to eq(2)
    end
  end

  it 'backfills missing canonical net clubs from active and closed nets' do
    club = Tables::Club.create!(name: 'Metro Club')
    active_canonical = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    closed_canonical = Tables::CanonicalNet.create!(canonical_name: 'Metro Traffic Net')
    server = create_server
    Tables::Net.create!(
      server:,
      canonical_net: active_canonical,
      club:,
      host: server.host,
      name: 'Metro Weather Net',
      frequency: '146.52',
      mode: 'FM',
      band: '2m',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      im_enabled: true,
      started_at: Time.now
    )
    create_closed_net(canonical_net: closed_canonical, name: 'Metro Traffic Net', started_at: 1.day.ago).update!(club:)

    Rake::Task['canonical_nets:backfill'].reenable
    Rake::Task['canonical_nets:backfill'].invoke

    expect(active_canonical.reload.club_id).to eq(club.id)
    expect(closed_canonical.reload.club_id).to eq(club.id)
  end

  it 'renders canonical nets only on the club page and links by canonical name' do
    club = Tables::Club.create!(name: 'Metro Club', about_url: 'https://example.org')
    first = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net', club:)
    second = Tables::CanonicalNet.create!(canonical_name: 'Metro Traffic Net', club:)
    create_closed_net(canonical_net: first, name: 'Metro WX', started_at: 1.day.ago, club:)
    create_closed_net(canonical_net: second, name: 'Metro Traffic', started_at: 2.days.ago, club:)

    get "/group/#{CGI.escape(club.name)}"

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('/net/Metro+Weather+Net')
    expect(last_response.body).to include('/net/Metro+Traffic+Net')
    expect(last_response.body).not_to include('Metro WX')
    expect(last_response.body).not_to include('/net/Metro+Traffic"')
  end

  it 'links the homepage listing by canonical name' do
    server = create_server
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    create_active_net(server:, canonical_net:, name: 'Metro WX')

    get '/'

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('/net/Metro+Weather+Net')
    expect(last_response.body).not_to include("/nets/#{canonical_net.id}")
  end

  it 'returns canonical names from /api/nets' do
    server = create_server
    canonical_club = Tables::Club.create!(name: 'Metro Club')
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net', club: canonical_club)
    create_active_net(server:, canonical_net:, name: 'Metro WX')

    get '/api/nets'

    expect(last_response.status).to eq(200)
    net_json = JSON.parse(last_response.body).fetch('nets').first
    expect(net_json['name']).to eq('Metro Weather Net')
    expect(net_json['logged_name']).to eq('Metro WX')
    expect(net_json['club_id']).to eq(canonical_club.id)
  end

  it 'returns canonical nets from /api/group/:id using the most recent real net id and details' do
    server = create_server
    club = Tables::Club.create!(name: 'Metro Club')
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net', club:)
    Tables::Net.create!(
      server:,
      canonical_net:,
      club:,
      host: server.host,
      name: 'Metro WX',
      frequency: '146.52',
      mode: 'FM',
      band: '2m',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      im_enabled: true,
      started_at: 2.days.ago
    )
    recent_closed_net = Tables::ClosedNet.create!(
      canonical_net:,
      club:,
      name: 'Metro WX',
      frequency: '444.55',
      mode: 'FM',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      band: '70cm',
      started_at: 1.day.ago,
      ended_at: 23.hours.ago,
      host: 'www.netlogger.org',
      checkin_count: 0,
      message_count: 0,
      monitor_count: 0
    )

    get "/api/group/#{club.id}"

    expect(last_response.status).to eq(200)
    net_json = JSON.parse(last_response.body).fetch('nets').first
    expect(net_json).to eq(
      'id' => recent_closed_net.id,
      'name' => 'Metro Weather Net',
      'band' => '70cm',
      'mode' => 'FM',
      'frequency' => '444.55'
    )
  end

  it 'renders canonical nets on the admin club edit page and hides individual alias names' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    club = Tables::Club.create!(name: 'Metro Club')
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net', club:)
    create_closed_net(canonical_net:, name: 'Metro WX', started_at: 1.day.ago, club:)

    get "/admin/clubs/#{club.id}/edit", {}, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include("/admin/canonical-nets/#{canonical_net.id}")
    expect(last_response.body).to include('Metro Weather Net')
    expect(last_response.body).not_to include('Metro WX')
    expect(last_response.body).to include('Add net')
    expect(last_response.body).to include('/api/admin/canonical-nets/search')
    expect(last_response.body).to include("[#{canonical_net.id}]")
  end

  it 'associates an existing canonical net with a club from the admin club edit page' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    club = Tables::Club.create!(name: 'Metro Club')
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')

    post "/admin/clubs/#{club.id}/canonical-nets", { canonical_net_id: canonical_net.id }, session_env_for(admin)

    expect(last_response.status).to eq(302)
    expect(last_response.headers['Location']).to eq("http://example.org/admin/clubs/#{club.id}/edit")
    expect(canonical_net.reload.club_id).to eq(club.id)
  end

  it 'excludes already-associated canonical nets from admin canonical net search' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    excluded = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    included = Tables::CanonicalNet.create!(canonical_name: 'Metro Traffic Net')

    get '/api/admin/canonical-nets/search', { q: 'Metro', exclude_ids: excluded.id.to_s }, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).not_to include('Metro Weather Net')
    expect(last_response.body).to include('Metro Traffic Net')
  end

  it 'renders the canonical net via /net/:canonical_name with the canonical title and alias label' do
    server = create_server
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    create_active_net(server:, canonical_net:, name: 'Metro WX')
    stub_netlogger_xml_updates

    get "/net/#{CGI.escape(canonical_net.canonical_name)}"

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('Metro Weather Net')
    expect(last_response.body).to include('Logged as Metro WX')
  end

  it 'renders an active representative net when visiting a canonical name with no exact active name match' do
    server = create_server
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'The Do Nothing Net')
    Tables::Net.create!(
      server:,
      canonical_net:,
      host: server.host,
      name: 'DO NOTHING NET',
      frequency: '7.200',
      mode: 'LSB',
      band: '40m',
      net_control: 'KI5ZDF',
      net_logger: 'KI5ZDF-TIM R - v3.1.7L',
      im_enabled: true,
      started_at: Time.now
    )
    create_closed_net(canonical_net:, name: 'DO NOTHING NET', started_at: 1.day.ago)
    stub_netlogger_xml_updates

    get "/net/#{CGI.escape(canonical_net.canonical_name)}"

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('The Do Nothing Net')
    expect(last_response.body).to include('Logged as DO NOTHING NET')
  end

  it 'supports OR search terms on the canonical admin page' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    Tables::CanonicalNet.create!(canonical_name: 'SATERDAY NIGHT 2M SIMPLEX NET')
    Tables::CanonicalNet.create!(canonical_name: 'Saturday Night 2m Simplex Net')
    Tables::CanonicalNet.create!(canonical_name: 'Unrelated Net')

    get '/admin/canonical-nets', { name: 'SATERDAY NIGHT 2M SIMPLEX NET|Saturday Night 2m' }, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('SATERDAY NIGHT 2M SIMPLEX NET')
    expect(last_response.body).to include('Saturday Night 2m Simplex Net')
    expect(last_response.body).not_to include('Unrelated Net')
  end

  it 'opens suggested merges separately and stays there after refreshing' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    get '/admin/canonical-nets', {}, session_env_for(admin)
    expect(last_response.body).to include('href="/admin/canonical-nets?view=suggestions"')
    post '/admin/canonical-nets/rebuild-suggestions', {}, session_env_for(admin)
    expect(last_response.location).to end_with('/admin/canonical-nets?view=suggestions')
    follow_redirect!
    expect(last_response.body).to include('aria-current="page">Suggested merges', 'No suggested merges')
    expect(last_response.body).not_to include('Recent activity')
  end

  it 'shows per-name counts in suggested merges' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    first = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    second = Tables::CanonicalNet.create!(canonical_name: 'Metro WX Net')
    create_closed_net(canonical_net: first, name: 'Metro Weather Net', started_at: 2.days.ago)
    create_closed_net(canonical_net: first, name: 'Metro WX', started_at: 1.day.ago)
    create_closed_net(canonical_net: second, name: 'Metro WX Net', started_at: 3.days.ago)
    create_closed_net(canonical_net: second, name: 'Metro Weather', started_at: 4.days.ago)
    Tables::SuggestedCanonicalNetMerge.create!(
      signature: '146.52::2m::metro',
      frequency: '146.52',
      band: '2m',
      normalized_name: 'metro weather net',
      canonical_net_ids: [first.id, second.id].to_json,
      raw_names: ['Metro Weather Net', 'Metro WX Net'].to_json
    )

    get '/admin/canonical-nets', { view: 'suggestions' }, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('Metro Weather Net (1)')
    expect(last_response.body).to include('Metro WX (1)')
    expect(last_response.body).to include('Metro WX Net (1)')
    expect(last_response.body).to include('Metro Weather (1)')
  end

  it 'prefills suggested merge name with the most common underlying name' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    first = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    second = Tables::CanonicalNet.create!(canonical_name: 'Metro WX Net')
    create_closed_net(canonical_net: first, name: 'Metro WX', started_at: 4.days.ago)
    create_closed_net(canonical_net: first, name: 'Metro WX', started_at: 3.days.ago)
    create_closed_net(canonical_net: second, name: 'Metro WX', started_at: 2.days.ago)
    create_closed_net(canonical_net: second, name: 'Metro Weather Net', started_at: 1.day.ago)
    Tables::SuggestedCanonicalNetMerge.create!(
      signature: '146.52::2m::metro-common',
      frequency: '146.52',
      band: '2m',
      normalized_name: 'metro weather net',
      canonical_net_ids: [first.id, second.id].to_json,
      raw_names: ['Metro Weather Net', 'Metro WX Net'].to_json
    )

    get '/admin/canonical-nets', { view: 'suggestions' }, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('name="canonical_name"')
    expect(last_response.body).to include('value="Metro WX"')
  end

  it 'returns canonical net search suggestions for the admin detail page' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    target = Tables::CanonicalNet.create!(canonical_name: 'Saturday Night 2M Simplex Net')
    other = Tables::CanonicalNet.create!(canonical_name: 'SATERDAY NIGHT 2M SIMPLEX NET')
    create_closed_net(canonical_net: other, name: 'SATERDAY NIGHT 2M SIMPLEX NET', started_at: 1.day.ago)

    get '/api/admin/canonical-nets/search', { q: 'SATERDAY', exclude_id: target.id }, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq([
      {
        'id' => other.id,
        'canonical_name' => 'SATERDAY NIGHT 2M SIMPLEX NET',
        'aliases' => [],
        'active_count' => 0,
        'closed_count' => 1
      }
    ])
  end

  it 'renders canonical net merge search controls on the admin detail page' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Saturday Night 2M Simplex Net')

    get "/admin/canonical-nets/#{canonical_net.id}", {}, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include('Search canonical nets:')
    expect(last_response.body).to include('/api/admin/canonical-nets/search')
    expect(last_response.body).to include('Merge Into This Canonical Net')
  end

  it 'renames a canonical net from the admin detail page route' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')

    patch "/admin/canonical-nets/#{canonical_net.id}",
          { canonical_name: 'Metro WX Net' },
          session_env_for(admin)

    expect(last_response.status).to eq(302)
    expect(last_response.headers['Location']).to eq("http://example.org/admin/canonical-nets?name=#{CGI.escape('Metro WX Net')}")
    expect(canonical_net.reload.canonical_name).to eq('Metro WX Net')
  end

  it 'shows the canonical admin link on closed net pages for admins' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Saturday Night 2M Simplex Net')
    closed_net = create_closed_net(canonical_net:, name: 'SATERDAY NIGHT 2M SIMPLEX NET', started_at: 1.day.ago)

    get "/closed-net/#{closed_net.id}", {}, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include("/admin/canonical-nets?name=#{CGI.escape(canonical_net.canonical_name)}")
    expect(last_response.body).to include('canonical admin page')
  end

  it 'shows the canonical admin link on name-based closed net pages for admins' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Saturday Night 2M Simplex Net')
    create_closed_net(canonical_net:, name: 'SATERDAY NIGHT 2M SIMPLEX NET', started_at: 1.day.ago)

    get "/net/#{CGI.escape('SATERDAY NIGHT 2M SIMPLEX NET')}", {}, session_env_for(admin)

    expect(last_response.status).to eq(200)
    expect(last_response.body).to include("/admin/canonical-nets?name=#{CGI.escape(canonical_net.canonical_name)}")
    expect(last_response.body).to include('canonical admin page')
  end

  it 'returns closed canonical net metadata from api/net_id for an alias' do
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    closed_net = create_closed_net(canonical_net:, name: 'Metro WX', started_at: 1.day.ago)

    get "/api/net_id/#{CGI.escape('Metro WX')}"

    expect(last_response.status).to eq(404)
    expect(JSON.parse(last_response.body)).to eq(
      'error' => 'net closed',
      'closedNetId' => closed_net.id,
      'canonicalNetId' => canonical_net.id
    )
  end

  it 'favorites a canonical net by name and unfavorites it by id' do
    user = create_user(call_sign: 'K1ABC')
    canonical_net = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')

    post "/api/favorite_net/#{CGI.escape(canonical_net.canonical_name)}", {}, auth_headers_for(user)

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq('favorited' => true)
    expect(user.favorite_nets.find_by!(canonical_net_id: canonical_net.id).net_name).to eq('Metro Weather Net')

    post "/api/unfavorite_net/#{canonical_net.id}", {}, auth_headers_for(user)

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq('favorited' => false)
    expect(user.favorite_nets.where(canonical_net_id: canonical_net.id)).to be_empty
  end

  it 'shows automatic links once and filters them separately from manual merges' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    target = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    create_closed_net(canonical_net: target, name: target.canonical_name, started_at: 1.day.ago)
    server = create_server
    net = create_active_net(server:, canonical_net: nil, name: 'Metro-Weather')
    Tables::ClosedNet.from_net(net).save!
    net.destroy!
    create_active_net(server:, canonical_net: nil, name: 'Metro-Weather')
    expect(Tables::CanonicalNetEvent.count).to eq(1)

    source = Tables::CanonicalNet.create!(canonical_name: 'Old WX <script>alert(1)</script>')
    target.merge!(other_groups: [source], canonical_name: target.canonical_name, actor: admin.call_sign)
    get '/admin/canonical-nets', {}, session_env_for(admin)
    expect(last_response.body).to include('Merged by K1ADMIN', 'Metro-Weather', '146.52 · 2m · FM')
    expect(last_response.body).not_to include('<script>alert(1)</script>')
    expect(last_response.body.index('Old WX')).to be < last_response.body.index('Metro-Weather')

    get '/admin/canonical-nets', { kind: 'automatic' }, session_env_for(admin)
    expect(last_response.body).to include('Metro-Weather')
    expect(last_response.body).not_to include('Old WX')
    get '/admin/canonical-nets', { kind: 'manual' }, session_env_for(admin)
    expect(last_response.body).to include('Old WX')
    expect(last_response.body).not_to include('Metro-Weather')
  end

  it 'paginates activity by event time and preserves the filter' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    target = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    21.times do |i|
      Tables::CanonicalNetEvent.record!(target, kind: 'manual', source_names: ["Group #{i}."], created_at: i.hours.ago)
    end
    get '/admin/canonical-nets', { kind: 'manual' }, session_env_for(admin)
    expect(last_response.body).to include('Group 0.')
    expect(last_response.body).not_to include('Group 20.')
    cursor = last_response.body[/kind=manual&amp;before=(\d+)/, 1]
    get '/admin/canonical-nets', { kind: 'manual', before: cursor }, session_env_for(admin)
    expect(last_response.body).to include('Group 20.')
    expect(last_response.body).not_to include('Group 19.')
  end

  it 'keeps merge history after the destination is removed' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    target = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    source = Tables::CanonicalNet.create!(canonical_name: 'Old WX')
    target.merge!(other_groups: [source], canonical_name: target.canonical_name)
    target.destroy!
    get '/admin/canonical-nets', {}, session_env_for(admin)
    expect(last_response.body).to include('Old WX', 'Metro Weather Net (no longer listed)')
  end

  it 'merges canonical nets through the admin route' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    target = Tables::CanonicalNet.create!(canonical_name: 'Metro Weather Net')
    source = Tables::CanonicalNet.create!(canonical_name: 'Metro WX')
    user = create_user(call_sign: 'K1FAVE')
    favorite = Tables::FavoriteNet.create!(user:, canonical_net: source)

    post '/admin/canonical-nets/merge',
         { canonical_net_ids: [target.id, source.id], canonical_name: 'Merged Metro Net' },
         session_env_for(admin)

    expect(last_response.status).to eq(302)
    expect(last_response.headers['Location']).to eq('http://example.org/admin/canonical-nets?name=Merged+Metro+Net')
    event = Tables::CanonicalNetEvent.sole
    expect(event.actor).to eq('K1ADMIN')
    expect(event.source_names).to contain_exactly('Metro Weather Net', 'Metro WX')
    expect(event.canonical_name).to eq('Merged Metro Net')
    expect(target.reload.canonical_name).to eq('Merged Metro Net')
    expect(Tables::CanonicalNet.exists?(source.id)).to eq(false)
    expect(favorite.reload.canonical_net_id).to eq(target.id)
    expect(favorite.reload.net_name).to eq('Merged Metro Net')
  end

  it 'merges into an existing canonical net when the requested canonical name already exists' do
    admin = create_user(call_sign: 'K1ADMIN')
    admin.update!(admin: true)
    existing_target = Tables::CanonicalNet.create!(canonical_name: 'YL SYSTEM 17 METER SESSION')
    first = Tables::CanonicalNet.create!(canonical_name: 'YL SYS 17M SESSION')
    second = Tables::CanonicalNet.create!(canonical_name: 'YL System 17 Meter Sess')

    post '/admin/canonical-nets/merge',
         { canonical_net_ids: [first.id, second.id], canonical_name: existing_target.canonical_name },
         session_env_for(admin)

    expect(last_response.status).to eq(302)
    expect(Tables::CanonicalNet.exists?(first.id)).to eq(false)
    expect(Tables::CanonicalNet.exists?(second.id)).to eq(false)
    expect(Tables::CanonicalNet.exists?(existing_target.id)).to eq(true)
  end
end
